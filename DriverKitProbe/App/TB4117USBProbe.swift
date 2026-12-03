import SwiftUI
import UIKit

@main
struct TB4117USBProbeApp: App {
    var body: some Scene {
        WindowGroup { USBProbeView() }
    }
}

private struct USBProbeView: View {
    @State private var report: String?
    @State private var checking = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("在「设置 → 通用 → 驱动程序」启用 TB4117 USB Probe，再重新插入模组。")
                    Button("检查 USB 驱动", systemImage: "cable.connector") {
                        checking = true
                        Task {
                            let receipt = await Task.detached { TB4117CheckDriver() }.value
                            report = describe(receipt)
                            checking = false
                        }
                    }
                    .disabled(checking)

                    if let report {
                        Text(report).font(.system(.body, design: .monospaced)).textSelection(.enabled)
                        Button("复制诊断", systemImage: "doc.on.doc") {
                            UIPasteboard.general.string = report
                        }
                    }
                }
            }
            .navigationTitle("TB4117 USB Probe")
        }
    }

    private func describe(_ receipt: TB4117HostReceipt) -> String {
        var lines = ["USB 2BDF:0101 · 控制接口 0"]
        switch receipt.hostStage {
        case UInt32(TB4117HostMatch):
            lines.append("未找到已注册的驱动服务")
        case UInt32(TB4117HostOpen):
            lines.append("驱动已匹配，打开 UserClient 失败")
        case UInt32(TB4117HostRead):
            lines.append("UserClient 已打开，读取诊断失败")
        case UInt32(TB4117HostComplete):
            lines.append("驱动已匹配，UserClient 可读")
            let stages = ["未知", "打开 USB 接口", "读取协议版本长度", "读取协议版本", "读取完成"]
            let stage = Int(receipt.usbStage)
            lines += [
                "USB 阶段   \(stages.indices.contains(stage) ? stages[stage] : "未知")",
                "USB 状态   \(String(format: "0x%08X", receipt.usbStatus))",
                "声明长度   \(receipt.declaredLength)",
                "实收字节   \(receipt.receivedLength)"
            ]
            if receipt.usbStage == UInt32(TB4117StageComplete) {
                let bytes = [0, 8, 16, 24].map { UInt8(truncatingIfNeeded: receipt.version >> $0) }
                let version = bytes.prefix(while: { (32...126).contains($0) })
                lines.append("协议版本   \(String(decoding: version, as: UTF8.self))")
                lines.append("返回字节   \(bytes.map { String(format: "%02X", $0) }.joined(separator: " "))")
            }
            return lines.joined(separator: "\n")
        default:
            lines.append("收到未知的宿主状态")
        }
        lines.append("IOKit 状态 \(String(format: "0x%08X", receipt.hostStatus))")
        return lines.joined(separator: "\n")
    }
}
