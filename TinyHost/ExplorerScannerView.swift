import AVFoundation
import SwiftUI
import VisionKit

/// QR scanner (powered by Apple VisionKit DataScannerViewController) + manual URL input
/// + recent history sheet for Tiny Explorer (ADR-0037 Phase 4B).
struct ExplorerScannerView: View {
  let recentURLs: [String]
  let onSelectURL: (String) -> Void
  let onCancel: () -> Void

  @State private var manualInput = ""
  @State private var statusText = "将二维码对准画面，自动高亮识别"

  var body: some View {
    NavigationStack {
      VStack(spacing: 14) {
        ZStack {
          if DataScannerViewController.isSupported && DataScannerViewController.isAvailable {
            VisionQrScannerRepresentable(
              onStatusChange: { statusText = $0 },
              onScanned: { scanned in
                let generator = UINotificationFeedbackGenerator()
                generator.notificationOccurred(.success)
                onSelectURL(scanned)
              }
            )
            .frame(height: 360)
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))

            VStack {
              Spacer()
              Text(statusText)
                .font(.caption)
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(.black.opacity(0.55), in: Capsule())
                .padding(.bottom, 12)
            }
            .frame(height: 360)
            .allowsHitTesting(false)
          } else {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
              .fill(Color(uiColor: .secondarySystemBackground))
              .frame(height: 220)
              .overlay {
                VStack(spacing: 8) {
                  Image(systemName: "qrcode.viewfinder")
                    .font(.system(size: 36))
                    .foregroundStyle(.secondary)
                  Text("当前设备不支持实时扫码，请粘贴 tiny://e/IP:5189")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
                }
              }
          }
        }
        .padding(.horizontal)

        HStack(spacing: 8) {
          TextField("tiny://e/IP:5189 或 http://IP:5189", text: $manualInput)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .textFieldStyle(.roundedBorder)
          Button("打开") {
            let trimmed = manualInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { onSelectURL(trimmed) }
          }
          .buttonStyle(.borderedProminent)
          .disabled(manualInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(.horizontal)

        if !recentURLs.isEmpty {
          List {
            Section("最近连接") {
              ForEach(recentURLs, id: \.self) { item in
                Button {
                  onSelectURL(item)
                } label: {
                  Text(item)
                    .font(.caption.monospaced())
                    .lineLimit(2)
                }
              }
            }
          }
          .listStyle(.insetGrouped)
        } else {
          Spacer()
        }
      }
      .padding(.top, 10)
      .navigationTitle("Tiny Explorer 扫码调试")
      .navigationBarTitleDisplayMode(.inline)
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("关闭", action: onCancel)
        }
      }
    }
  }
}

private struct VisionQrScannerRepresentable: UIViewControllerRepresentable {
  let onStatusChange: (String) -> Void
  let onScanned: (String) -> Void

  func makeUIViewController(context: Context) -> VisionScannerHostController {
    let vc = VisionScannerHostController()
    vc.onStatusChange = onStatusChange
    vc.onScanned = onScanned
    return vc
  }

  func updateUIViewController(_ uiViewController: VisionScannerHostController, context: Context) {}
}

private final class VisionScannerHostController: UIViewController, DataScannerViewControllerDelegate {
  var onStatusChange: ((String) -> Void)?
  var onScanned: ((String) -> Void)?

  private var scanner: DataScannerViewController?
  private var didEmit = false

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .black

    let vc = DataScannerViewController(
      recognizedDataTypes: [.barcode(symbologies: [.qr])],
      qualityLevel: .balanced,
      recognizesMultipleItems: false,
      isHighFrameRateTrackingEnabled: true,
      isPinchToZoomEnabled: true,
      isGuidanceEnabled: true,
      isHighlightingEnabled: true
    )
    vc.delegate = self
    addChild(vc)
    vc.view.frame = view.bounds
    vc.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    view.addSubview(vc.view)
    vc.didMove(toParent: self)
    scanner = vc
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    didEmit = false
    authorizeAndStart()
  }

  override func viewWillDisappear(_ animated: Bool) {
    super.viewWillDisappear(animated)
    if let scanner, scanner.isScanning {
      scanner.stopScanning()
    }
  }

  private func authorizeAndStart() {
    let begin: () -> Void = { [weak self] in
      guard let self, let scanner = self.scanner, !scanner.isScanning else { return }
      do {
        try scanner.startScanning()
      } catch {
        self.onStatusChange?("启动扫码失败：\(error.localizedDescription)")
      }
    }
    switch AVCaptureDevice.authorizationStatus(for: .video) {
    case .authorized:
      begin()
    case .notDetermined:
      AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
        DispatchQueue.main.async {
          if granted {
            begin()
          } else {
            self?.onStatusChange?("未授予相机权限，请在系统设置中开启")
          }
        }
      }
    default:
      onStatusChange?("相机权限已关闭，请在设置中开启")
    }
  }

  func dataScanner(
    _ dataScanner: DataScannerViewController,
    didAdd addedItems: [RecognizedItem],
    allItems: [RecognizedItem]
  ) {
    handleItems(addedItems, scanner: dataScanner)
  }

  func dataScanner(
    _ dataScanner: DataScannerViewController,
    didUpdate updatedItems: [RecognizedItem],
    allItems: [RecognizedItem]
  ) {
    handleItems(updatedItems, scanner: dataScanner)
  }

  private func handleItems(_ items: [RecognizedItem], scanner: DataScannerViewController) {
    guard !didEmit else { return }
    for item in items {
      if case .barcode(let barcode) = item,
         let payload = barcode.payloadStringValue,
         !payload.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        didEmit = true
        scanner.stopScanning()
        onScanned?(payload)
        return
      }
    }
  }
}
