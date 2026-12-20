#if os(macOS)
import SwiftUI

struct DesktopConsent: View {
    @Binding var display: Bool
    @Binding var audio: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Toggle("允许切换到其他显示器", isOn: $display)
            Toggle("允许收听系统声音", isOn: $audio)
            if display || audio {
                Text("仅对本次允许控制生效。勾选无人值守时一并保存。系统声音可能包含通知，不会使用麦克风。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct ManagedConsent: View {
    @Binding var enabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("使用集中管理限制无人值守访问", isOn: $enabled)
            if enabled {
                Text("向协调服务提供两端公钥摘要和本机平台。管理员可限制或撤销访问。策略不可用时拒绝接入。")
                    .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}
#endif
