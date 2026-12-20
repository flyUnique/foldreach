import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

#if os(macOS)
struct PairingCode: View {
    let code: String
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 1).interpolation(.none).resizable()
                    .accessibilityLabel("配对二维码")
            } else { ProgressView() }
        }
        .frame(width: 180, height: 180)
        .padding(10).background(.white, in: RoundedRectangle(cornerRadius: 12))
        .task(id: code) {
            let data = Data(code.utf8)
            image = await Task.detached {
                let qr = CIFilter.qrCodeGenerator()
                qr.message = data
                qr.correctionLevel = "L"
                guard let output = qr.outputImage else { return nil as CGImage? }
                return CIContext().createCGImage(output, from: output.extent)
            }.value
        }
    }
}
#else
import VisionKit

struct PairingScanner: UIViewControllerRepresentable {
    let read: (String?) -> Void

    static var available: Bool { DataScannerViewController.isSupported && DataScannerViewController.isAvailable }
    func makeCoordinator() -> Coordinator { Coordinator(read) }
    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])])
        scanner.delegate = context.coordinator
        do { try scanner.startScanning() }
        catch { Task { @MainActor in read(nil) } }
        return scanner
    }
    func updateUIViewController(_ scanner: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        scanner.stopScanning()
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let read: (String?) -> Void
        init(_ read: @escaping (String?) -> Void) { self.read = read }
        func dataScanner(_ scanner: DataScannerViewController, didAdd addedItems: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            for case .barcode(let barcode) in addedItems {
                if let value = barcode.payloadStringValue, value.hasPrefix("foldreach:") {
                    scanner.stopScanning()
                    read(value)
                    return
                }
            }
        }
        func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            read(nil)
        }
    }
}
#endif
