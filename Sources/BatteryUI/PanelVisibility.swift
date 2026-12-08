import Combine
import Foundation

/// 面板是否正在显示。
///
/// `NSPopover` 关闭后 SwiftUI 视图仍可能留在内存里，`TimelineView(.animation)`
/// 会继续按帧唤醒。把可见性单独抽出来，让装饰动画在面板收起时彻底暂停。
@MainActor
public final class PanelVisibility: ObservableObject {
    public static let shared = PanelVisibility()

    @Published public private(set) var isVisible = false

    private init() {}

    public func setVisible(_ visible: Bool) {
        guard isVisible != visible else { return }
        isVisible = visible
    }
}
