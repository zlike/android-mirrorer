import ADBKit
import CoreImage.CIFilterBuiltins
import SwiftUI

struct PairingQRCodeView: View {
    let qr: QRPairing

    var body: some View {
        if let image = image {
            Image(nsImage: image)
                .interpolation(.none)
                .resizable()
                .frame(width: 170, height: 170)
                .accessibilityLabel("Wireless Debugging pairing QR code")
        } else {
            Text("Unable to create the pairing QR code. Use Pair… to connect manually.")
        }
    }

    private var image: NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(qr.payload.utf8)
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 5, y: 5)),
              let image = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }
}
