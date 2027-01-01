import AVFoundation
import CoreImage.CIFilterBuiltins
import SwiftUI

struct QRScannerSheet: View {
    let onValidToken: (FleetKey) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var torchOn = false
    @State private var invalidNotice: String?

    var body: some View {
        ZStack {
            CameraPreviewRepresentable(torchOn: $torchOn) { raw in
                handleScanned(raw)
            }
            .ignoresSafeArea()

            // Translucent mask with clear central reticle window
            GeometryReader { geo in
                let box = min(geo.size.width, geo.size.height) * 0.68
                ZStack {
                    Color.black.opacity(0.55)
                        .ignoresSafeArea()
                        .reverseMask {
                            RoundedRectangle(cornerRadius: 24, style: .continuous)
                                .frame(width: box, height: box)
                        }

                    ScannerBrackets()
                        .stroke(FerryTheme.lime, style: StrokeStyle(lineWidth: 3.5, lineCap: .round, lineJoin: .round))
                        .frame(width: box, height: box)
                }
            }

            VStack {
                HStack {
                    Button {
                        FerryHaptics.tap()
                        dismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 40, height: 40)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .buttonStyle(FerryPressButtonStyle())

                    Spacer()

                    Button {
                        FerryHaptics.tap()
                        torchOn.toggle()
                    } label: {
                        Image(systemName: torchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(torchOn ? .black : .white)
                            .frame(width: 40, height: 40)
                            .background(torchOn ? AnyShapeStyle(FerryTheme.lime) : AnyShapeStyle(.ultraThinMaterial), in: Circle())
                    }
                    .buttonStyle(FerryPressButtonStyle())
                    .accessibilityLabel("Toggle flashlight")
                }
                .padding(.horizontal, 20)
                .padding(.top, 14)

                Spacer()

                VStack(spacing: 10) {
                    if let notice = invalidNotice {
                        Label(notice, systemImage: "exclamationmark.triangle.fill")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(FerryTheme.amber)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(.ultraThinMaterial, in: Capsule())
                            .transition(.opacity.combined(with: .scale(scale: 0.96)))
                    }
                    Text("Point at the QR code shown by Ferry\non your Mac, Linux, or iPhone")
                        .font(.subheadline.weight(.medium))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 11)
                        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
                }
                .padding(.bottom, 34)
                .animation(FerryTheme.uiSpring, value: invalidNotice)
            }
        }
        .background(.black)
    }

    private func handleScanned(_ raw: String) {
        if let key = try? FleetKey.fromToken(raw) {
            FerryHaptics.success()
            onValidToken(key)
            dismiss()
        } else {
            FerryHaptics.warning()
            invalidNotice = "Not a Ferry pairing QR code"
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                invalidNotice = nil
            }
        }
    }
}

private extension View {
    func reverseMask<Mask: View>(@ViewBuilder _ mask: () -> Mask) -> some View {
        self.mask(
            Rectangle()
                .overlay(alignment: .center) {
                    mask().blendMode(.destinationOut)
                }
                .compositingGroup()
        )
    }
}

private struct ScannerBrackets: Shape {
    func path(in rect: CGRect) -> Path {
        let len: CGFloat = 28
        let r: CGFloat = 20
        var p = Path()

        // Top-left
        p.move(to: CGPoint(x: rect.minX, y: rect.minY + len))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        p.addQuadCurve(to: CGPoint(x: rect.minX + r, y: rect.minY), control: CGPoint(x: rect.minX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.minX + len, y: rect.minY))

        // Top-right
        p.move(to: CGPoint(x: rect.maxX - len, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        p.addQuadCurve(to: CGPoint(x: rect.maxX, y: rect.minY + r), control: CGPoint(x: rect.maxX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + len))

        // Bottom-right
        p.move(to: CGPoint(x: rect.maxX, y: rect.maxY - len))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        p.addQuadCurve(to: CGPoint(x: rect.maxX - r, y: rect.maxY), control: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.maxX - len, y: rect.maxY))

        // Bottom-left
        p.move(to: CGPoint(x: rect.minX + len, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        p.addQuadCurve(to: CGPoint(x: rect.minX, y: rect.maxY - r), control: CGPoint(x: rect.minX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - len))

        return p
    }
}

private struct CameraPreviewRepresentable: UIViewControllerRepresentable {
    @Binding var torchOn: Bool
    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> ScannerVC {
        let vc = ScannerVC()
        vc.onCode = onCode
        return vc
    }

    func updateUIViewController(_ uiViewController: ScannerVC, context: Context) {
        uiViewController.setTorch(torchOn)
    }

    final class ScannerVC: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onCode: ((String) -> Void)?
        private let session = AVCaptureSession()
        private var preview: AVCaptureVideoPreviewLayer?
        private var videoDevice: AVCaptureDevice?
        private var lastScanTime: Date = .distantPast

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black

            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else {
                showCameraUnavailable()
                return
            }
            self.videoDevice = device
            session.addInput(input)

            let output = AVCaptureMetadataOutput()
            if session.canAddOutput(output) {
                session.addOutput(output)
                output.setMetadataObjectsDelegate(self, queue: .main)
                output.metadataObjectTypes = [.qr]
            }

            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            layer.frame = view.bounds
            view.layer.addSublayer(layer)
            preview = layer

            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                self?.session.startRunning()
            }
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            preview?.frame = view.bounds
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            setTorch(false)
            if session.isRunning {
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.session.stopRunning()
                }
            }
        }

        func setTorch(_ on: Bool) {
            guard let dev = videoDevice, dev.hasTorch else { return }
            try? dev.lockForConfiguration()
            dev.torchMode = on ? .on : .off
            dev.unlockForConfiguration()
        }

        func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard Date().timeIntervalSince(lastScanTime) > 1.2,
                  let obj = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  let val = obj.stringValue else { return }
            lastScanTime = Date()
            onCode?(val)
        }

        private func showCameraUnavailable() {
            let label = UILabel()
            label.text = "Camera unavailable.\nPaste the pair link or use a 6-digit PIN instead."
            label.textColor = .white
            label.numberOfLines = 0
            label.textAlignment = .center
            label.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(label)
            NSLayoutConstraint.activate([
                label.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                label.centerYAnchor.constraint(equalTo: view.centerYAnchor),
                label.leadingAnchor.constraint(greaterThanOrEqualTo: view.leadingAnchor, constant: 28),
                label.trailingAnchor.constraint(lessThanOrEqualTo: view.trailingAnchor, constant: -28),
            ])
        }
    }
}

enum QRImage {
    static func render(_ string: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
        let ctx = CIContext()
        guard let cg = ctx.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
