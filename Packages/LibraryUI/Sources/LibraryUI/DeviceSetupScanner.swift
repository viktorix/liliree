import AVFoundation
import SwiftUI
import VisionKit

public struct DeviceSetupScanner: View {
    fileprivate enum CameraState {
        case checking, ready, unsupported, denied, unavailable

        var message: LocalizedStringKey? {
            switch self {
            case .unsupported: "This device can't scan setup codes."
            case .denied: "Liliree doesn't have access to the camera."
            case .unavailable: "The camera is unavailable."
            case .checking, .ready: nil
            }
        }
    }

    @State private var camera: CameraState = .checking
    @State private var wrongCode = false
    private let onCode: (URL) -> Void
    private let onManualEntry: () -> Void
    private let onCancel: () -> Void

    public init(onCode: @escaping (URL) -> Void, onManualEntry: @escaping () -> Void, onCancel: @escaping () -> Void) {
        self.onCode = onCode
        self.onManualEntry = onManualEntry
        self.onCancel = onCancel
    }

    public var body: some View {
        NavigationStack {
            Group {
                if camera == .ready {
                    QRScanner { value in
                        guard let url = URL(string: value), DeviceSetupLink.isSetupURL(url) else {
                            wrongCode = true
                            return false
                        }
                        onCode(url)
                        return true
                    } unavailable: {
                        camera = .unavailable
                    }
                    .safeAreaInset(edge: .bottom) {
                        if wrongCode {
                            WrongCodeNotice()
                        }
                    }
                } else if let message = camera.message {
                    CameraNotice(message: message, onManualEntry: onManualEntry)
                } else {
                    ProgressView()
                }
            }
            .navigationTitle(Text("Scan Setup Code", bundle: .module))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(action: onCancel) { Text("Cancel", bundle: .module) }
                }
            }
        }
        .task { await checkCamera() }
    }

    private func checkCamera() async {
        guard DataScannerViewController.isSupported else {
            camera = .unsupported
            return
        }
        let authorized: Bool
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: authorized = true
        case .notDetermined: authorized = await AVCaptureDevice.requestAccess(for: .video)
        default: authorized = false
        }
        guard !Task.isCancelled else { return }
        camera = authorized ? (DataScannerViewController.isAvailable ? .ready : .unavailable) : .denied
    }
}

private struct CameraNotice: View {
    let message: LocalizedStringKey
    var onManualEntry: () -> Void = {}

    var body: some View {
        VStack(spacing: 16) {
            Text(message, bundle: .module)
            Button(action: onManualEntry) {
                Text("Enter your server address instead", bundle: .module)
            }
            .buttonStyle(.borderedProminent)
        }
        .multilineTextAlignment(.center)
        .padding()
    }
}

private struct WrongCodeNotice: View {
    var body: some View {
        Text("This isn't a Liliree setup code.", bundle: .module)
            .padding()
            .frame(maxWidth: .infinity)
            .background(.regularMaterial)
            .onAppear {
                AccessibilityNotification.Announcement(
                    String(localized: "This isn't a Liliree setup code.", bundle: .module)
                ).post()
            }
    }
}

private struct QRScanner: UIViewControllerRepresentable {
    let onCode: (String) -> Bool
    let unavailable: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCode: onCode, unavailable: unavailable)
    }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            isGuidanceEnabled: true, isHighlightingEnabled: true
        )
        let coordinator = context.coordinator
        controller.delegate = coordinator
        coordinator.start = Task { @MainActor [weak controller, weak coordinator] in
            guard let controller, !Task.isCancelled else { return }
            do {
                try controller.startScanning()
            } catch {
                coordinator?.unavailable()
            }
        }
        return controller
    }

    func updateUIViewController(_ controller: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: DataScannerViewController, coordinator: Coordinator) {
        coordinator.start?.cancel()
        controller.delegate = nil
        controller.stopScanning()
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let onCode: (String) -> Bool
        let unavailable: () -> Void
        var start: Task<Void, Never>?
        private var accepted = false

        init(onCode: @escaping (String) -> Bool, unavailable: @escaping () -> Void) {
            self.onCode = onCode
            self.unavailable = unavailable
        }

        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            guard !accepted else { return }
            for item in addedItems {
                if case let .barcode(barcode) = item, onCode(barcode.payloadStringValue ?? "") {
                    accepted = true
                    scanner.stopScanning()
                    return
                }
            }
        }

        func dataScanner(_ scanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            unavailable()
        }
    }
}


#Preview("Unsupported Scanner") {
    CameraNotice(message: DeviceSetupScanner.CameraState.unsupported.message!)
}

#Preview("Camera Access Denied") {
    CameraNotice(message: DeviceSetupScanner.CameraState.denied.message!)
}

#Preview("Camera Unavailable") {
    CameraNotice(message: DeviceSetupScanner.CameraState.unavailable.message!)
}

#Preview("Unrelated QR Code") {
    Color.black.safeAreaInset(edge: .bottom) { WrongCodeNotice() }
}
