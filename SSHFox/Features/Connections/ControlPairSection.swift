import SwiftUI
import CoreImage.CIFilterBuiltins
#if os(iOS)
import VisionKit
import AVFoundation
#endif

/// 两端交换公钥后在本机核对同一个短码，不通过中转服务器信任新设备。
struct ControlPairSection: View {
    @EnvironmentObject private var appState: AppState
    let host: SSHHost
    let onChange: () -> Void

    @State private var pair: ControlPair?
    @State private var pairing = false
    @State private var revoking = false
    @State private var failure: String?

    var body: some View {
        Section {
            if let pair {
                LabeledContent("已配对设备", value: String(pair.peerID.prefix(12)))
                LabeledContent("核对码", value: pair.verification)
                    .monospacedDigit()
            }
            if let failure { Text(failure).foregroundStyle(.red) }
            if pair != nil || failure != nil {
                Button("解除本机配对", role: .destructive) { revoking = true }
                    .buttonStyle(.borderless)
            } else if !host.hasTrustedHostKey || host.isLocal {
                Text("请先连接远程服务器并核对主机指纹。").foregroundStyle(.secondary)
            } else {
                Button { pairing = true } label: {
                    Label("配对另一台设备", systemImage: "qrcode")
                }.buttonStyle(.borderless)
            }
        } header: {
            Text("设备配对")
        } footer: {
            Text("仅配对自己的可信设备。配对后，对端可以查看这台服务器的任务内容、批准操作或停止任务。")
        }
        .onAppear(perform: refresh)
        .onChange(of: host) { _, _ in refresh() }
        .sheet(isPresented: $pairing) {
            PairExchange(host: host) {
                pairing = false
                refresh()
                onChange()
            }
        }
        .confirmationDialog("解除本机配对？", isPresented: $revoking, titleVisibility: .visible) {
            Button("解除本机配对", role: .destructive) {
                ControlPair.revoke(hostID: host.id, keychain: appState.keychain)
                refresh()
                onChange()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("本机将删除配对密钥，无法再解密旧检查点。请在另一端也解除配对。已保存的对话和服务器文件不会删除。")
        }
    }

    private func refresh() {
        pair = nil
        failure = nil
        do { pair = try ControlPair.load(host: host, keychain: appState.keychain) }
        catch { failure = error.localizedDescription }
    }
}

private struct PairExchange: View {
    @EnvironmentObject private var appState: AppState
    @Environment(\.dismiss) private var dismiss
    let host: SSHHost
    let completed: () -> Void
    @State private var invite: ControlPair.Invitation?
    @State private var input = ""
    @State private var candidate: ControlPair?
    @State private var qr: CGImage?
    @State private var failure: String?
    @State private var copied = false
    @State private var confirmed = false
    @State private var scanner = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("配对设备").font(.headline)
                Spacer()
                Button("取消") { dismiss() }
            }.padding()
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    Text("\(host.username)@\(host.hostname)").font(.callout.monospaced())
                    Text("在两台设备上打开同一服务器的配对页，分别扫描或复制对方的公钥码。核对完成前请勿关闭页面。")
                    if let qr {
                        Image(decorative: qr, scale: 1)
                            .interpolation(.none).resizable().aspectRatio(contentMode: .fit)
                            .frame(width: 200, height: 200)
                            .padding(14).background(.white, in: RoundedRectangle(cornerRadius: 10))
                            .frame(maxWidth: .infinity)
                    }
                    if let invite {
                        Text(invite.code).font(.caption.monospaced()).textSelection(.enabled)
                        Button(copied ? "已复制本机公钥码" : "复制本机公钥码") {
                            Self.copy(invite.code)
                            copied = true
                        }.buttonStyle(.bordered)
                        Divider()
                        TextField("粘贴另一台设备的公钥码", text: $input, axis: .vertical)
                            .lineLimit(1...4).font(.callout.monospaced())
                            .textFieldStyle(.roundedBorder)
                            .autocorrectionDisabled()
                            .textInputAutocapitalization(.never)
                            .onChange(of: input) { _, code in verify(code) }
                        #if os(iOS)
                        if DataScannerViewController.isSupported {
                            Button { scan() } label: {
                                Label("扫描对方二维码", systemImage: "qrcode.viewfinder")
                            }
                        }
                        #endif
                    }
                    if let failure { Text(failure).foregroundStyle(.red) }
                    if let candidate {
                        Text(candidate.verification)
                            .font(.title2.monospaced().bold())
                            .frame(maxWidth: .infinity)
                        Text("请当面核对两端显示的全部字符。如果不一致，请取消。")
                        Toggle("两端核对码完全一致", isOn: $confirmed)
                        Text("开启后会将该服务器的任务检查点加密写到远端，包含对话、源码、工具结果和待批内容。配对设备可代表你批准或拒绝操作、停止任务、追加指令及接管任务。已有的明文快照不会自动删除。")
                            .font(.callout).foregroundStyle(.secondary)
                        Button("确认配对并授权远程控制") {
                            do {
                                guard let live = appState.database.host(id: host.id) else { throw ControlPair.Failure.host }
                                try candidate.save(host: live, keychain: appState.keychain)
                                completed()
                            } catch { failure = error.localizedDescription }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(!confirmed)
                    }
                }.padding()
            }
        }
        .onAppear {
            guard invite == nil else { return }
            do {
                let item = try ControlPair.Invitation(host: host)
                invite = item
                let filter = CIFilter.qrCodeGenerator()
                filter.message = Data(item.code.utf8)
                filter.correctionLevel = "M"
                if let image = filter.outputImage {
                    qr = CIContext().createCGImage(image, from: image.extent)
                }
            } catch { failure = error.localizedDescription }
        }
        #if os(macOS)
        .frame(width: 460, height: 590)
        #else
        .sheet(isPresented: $scanner) {
            NavigationStack {
                PairScanner { result in
                    scanner = false
                    if let result { input = result }
                    else { failure = "无法使用相机，请粘贴对方公钥码。" }
                }
                .navigationTitle("扫描配对二维码")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("取消") { scanner = false }
                    }
                }
            }
        }
        #endif
    }

    private func verify(_ code: String) {
        candidate = nil
        confirmed = false
        failure = nil
        guard !code.isEmpty else { return }
        do { candidate = try invite?.match(code) }
        catch { failure = error.localizedDescription }
    }

    private static func copy(_ text: String) {
        #if os(macOS)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #else
        UIPasteboard.general.string = text
        #endif
    }

    #if os(iOS)
    private func scan() {
        Task {
            guard await AVCaptureDevice.requestAccess(for: .video), DataScannerViewController.isAvailable else {
                failure = "相机不可用。可在系统设置中授权相机，或直接粘贴对方公钥码。"
                return
            }
            scanner = true
        }
    }
    #endif
}

#if os(iOS)
private struct PairScanner: UIViewControllerRepresentable {
    let finish: (String?) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(finish: finish) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let view = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])],
                                             recognizesMultipleItems: false)
        view.delegate = context.coordinator
        Task { @MainActor in
            do { try view.startScanning() }
            catch { finish(nil) }
        }
        return view
    }

    func updateUIViewController(_ view: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ view: DataScannerViewController, coordinator: Coordinator) {
        view.stopScanning()
    }

    @MainActor
    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        let finish: (String?) -> Void
        private var scanned = false

        init(finish: @escaping (String?) -> Void) { self.finish = finish }

        func dataScanner(_ scanner: DataScannerViewController, didAdd items: [RecognizedItem],
                         allItems: [RecognizedItem]) {
            for case .barcode(let barcode) in items {
                guard !scanned, let code = barcode.payloadStringValue else { continue }
                scanned = true
                finish(code)
            }
        }
    }
}
#endif
