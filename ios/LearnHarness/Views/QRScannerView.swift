import AVFoundation
import SwiftUI
import UIKit

/// Full-screen camera sheet that scans the pairing QR code shown by `node lh-bridge.mjs pair`.
struct QRScanSheet: View {
    @Environment(\.dismiss) private var dismiss
    let onScan: (URL) -> Void
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            ZStack {
                QRScannerView(
                    onCode: { text in
                        guard let url = URL(string: text), PairingLink(url: url) != nil else {
                            problem = "That QR code isn’t a LearnHarness pairing code."
                            return
                        }
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        dismiss()
                        onScan(url)
                    },
                    onFailure: { problem = $0 }
                )
                .ignoresSafeArea()

                RoundedRectangle(cornerRadius: 28, style: .continuous)
                    .strokeBorder(.white.opacity(0.9), lineWidth: 3)
                    .frame(width: 300, height: 300)
                    .shadow(color: .black.opacity(0.4), radius: 12)
                    .accessibilityHidden(true)

                VStack {
                    Spacer()
                    Text(problem ?? "Point the camera at the QR code on your Mac.\nShow it with: node lh-bridge.mjs pair")
                        .font(.callout.weight(.medium))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 12)
                        .background(problem == nil ? AnyShapeStyle(.black.opacity(0.55)) : AnyShapeStyle(Color.red.opacity(0.85)),
                                    in: .rect(cornerRadius: 14))
                        .padding(.bottom, 40)
                }
            }
            .background(.black)
            .navigationTitle("Scan Pairing Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbarBackground(.visible, for: .navigationBar)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }
}

struct QRScannerView: UIViewControllerRepresentable {
    let onCode: (String) -> Void
    let onFailure: (String) -> Void

    func makeUIViewController(context: Context) -> QRScannerController {
        let controller = QRScannerController()
        controller.onCode = onCode
        controller.onFailure = onFailure
        return controller
    }

    func updateUIViewController(_ controller: QRScannerController, context: Context) {
        controller.onCode = onCode
        controller.onFailure = onFailure
    }
}

final class QRScannerController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
    var onCode: ((String) -> Void)?
    var onFailure: ((String) -> Void)?

    private let session = AVCaptureSession()
    private let sessionQueue = DispatchQueue(label: "learnharness.qr-scanner")
    private let preview = AVCaptureVideoPreviewLayer()
    private var rotation: AVCaptureDevice.RotationCoordinator?
    private var rotationObservation: NSKeyValueObservation?
    private var lastCode: String?

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        preview.videoGravity = .resizeAspectFill
        view.layer.addSublayer(preview)

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            configure()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async { [weak self] in
                    if granted { self?.configure() } else { self?.onFailure?(Self.deniedMessage) }
                }
            }
        default:
            onFailure?(Self.deniedMessage)
        }
    }

    private static let deniedMessage = "Allow camera access for LearnHarness in Settings › Privacy & Security › Camera, or type the pairing code instead."

    private func configure() {
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: device),
              session.canAddInput(input) else {
            onFailure?("This iPad’s camera isn’t available. Type the pairing code instead.")
            return
        }
        session.beginConfiguration()
        session.sessionPreset = .high
        session.addInput(input)
        let output = AVCaptureMetadataOutput()
        guard session.canAddOutput(output) else {
            session.commitConfiguration()
            onFailure?("The camera can’t scan codes right now. Type the pairing code instead.")
            return
        }
        session.addOutput(output)
        output.setMetadataObjectsDelegate(self, queue: .main)
        output.metadataObjectTypes = [.qr]
        session.commitConfiguration()
        preview.session = session

        // Keep the preview upright in every iPad orientation.
        let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: preview)
        rotation = coordinator
        rotationObservation = coordinator.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] coordinator, _ in
            let angle = coordinator.videoRotationAngleForHorizonLevelPreview
            DispatchQueue.main.async {
                guard let connection = self?.preview.connection, connection.isVideoRotationAngleSupported(angle) else { return }
                connection.videoRotationAngle = angle
            }
        }
        sessionQueue.async { [session] in session.startRunning() }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        preview.frame = view.bounds
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        sessionQueue.async { [session] in session.stopRunning() }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        guard let code = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue, code != lastCode else { return }
        lastCode = code
        onCode?(code)
    }
}
