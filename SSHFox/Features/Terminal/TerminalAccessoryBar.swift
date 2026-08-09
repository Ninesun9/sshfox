import UIKit

/// 终端键盘上方的快捷键栏。
///
/// 替换 SwiftTerm 自带的 `TerminalAccessory`:自带那个是最容易暴露"老旧"观感的地方
/// (方形按钮、系统灰、按键密集)。这里重做成圆角胶囊按钮 + 横向滚动,视觉与 iOS 键盘一致。
///
/// 设计取舍:不做「Ctrl 修饰键 toggle」。那需要拦截系统键盘的后续按键,
/// 依赖 SwiftTerm 内部的按键路由,脆弱且在手机上多一步操作;
/// 改为把常用 Ctrl 组合直接做成一个下拉菜单,点一次就发出去。
final class TerminalAccessoryBar: UIInputView {

    /// 向远端发送字节(经由 TerminalView.send,最终进入 SSH 输入流)。
    var onSend: (([UInt8]) -> Void)?
    /// 收起键盘。
    var onDismissKeyboard: (() -> Void)?

    private let scrollView = UIScrollView()
    private let stack = UIStackView()

    init() {
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 44), inputViewStyle: .keyboard)
        // 输入配件视图靠 autoresizing + intrinsicContentSize 自适应高度;
        // 这里若改成 translatesAutoresizingMaskIntoConstraints = false,键盘上方会塌成 0 高。
        allowsSelfSizing = true
        autoresizingMask = .flexibleHeight
        setUpUI()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: 44)
    }

    // MARK: - 构建

    private func setUpUI() {
        stack.axis = .horizontal
        stack.spacing = 6
        stack.alignment = .center
        stack.translatesAutoresizingMaskIntoConstraints = false

        scrollView.showsHorizontalScrollIndicator = false
        scrollView.translatesAutoresizingMaskIntoConstraints = false
        scrollView.addSubview(stack)
        addSubview(scrollView)

        let dismiss = makeButton(title: nil, systemImage: "keyboard.chevron.compact.down") { [weak self] in
            self?.onDismissKeyboard?()
        }
        dismiss.translatesAutoresizingMaskIntoConstraints = false
        addSubview(dismiss)

        NSLayoutConstraint.activate([
            scrollView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8),
            scrollView.topAnchor.constraint(equalTo: topAnchor, constant: 5),
            scrollView.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -5),
            scrollView.trailingAnchor.constraint(equalTo: dismiss.leadingAnchor, constant: -8),

            dismiss.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            dismiss.centerYAnchor.constraint(equalTo: centerYAnchor),

            stack.leadingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: scrollView.contentLayoutGuide.trailingAnchor),
            stack.topAnchor.constraint(equalTo: scrollView.contentLayoutGuide.topAnchor),
            stack.bottomAnchor.constraint(equalTo: scrollView.contentLayoutGuide.bottomAnchor),
            stack.heightAnchor.constraint(equalTo: scrollView.frameLayoutGuide.heightAnchor),
        ])

        buildItems()
    }

    private func buildItems() {
        stack.addArrangedSubview(makeButton(title: "esc") { [weak self] in
            self?.onSend?([0x1B])
        })
        stack.addArrangedSubview(makeButton(title: "tab") { [weak self] in
            self?.onSend?([0x09])
        })
        stack.addArrangedSubview(makeControlMenuButton())

        // 方向键
        stack.addArrangedSubview(makeButton(title: nil, systemImage: "arrow.left") { [weak self] in
            self?.onSend?([0x1B, 0x5B, 0x44])
        })
        stack.addArrangedSubview(makeButton(title: nil, systemImage: "arrow.up") { [weak self] in
            self?.onSend?([0x1B, 0x5B, 0x41])
        })
        stack.addArrangedSubview(makeButton(title: nil, systemImage: "arrow.down") { [weak self] in
            self?.onSend?([0x1B, 0x5B, 0x42])
        })
        stack.addArrangedSubview(makeButton(title: nil, systemImage: "arrow.right") { [weak self] in
            self?.onSend?([0x1B, 0x5B, 0x43])
        })

        // 手机键盘上难敲、终端里又高频的符号
        for symbol in ["|", "~", "/", "-", "_", "$", "*", ".", ":"] {
            stack.addArrangedSubview(makeButton(title: symbol) { [weak self] in
                self?.onSend?(Array(symbol.utf8))
            })
        }
    }

    /// 常用 Ctrl 组合:点一次直接发,不做修饰键状态。
    private func makeControlMenuButton() -> UIButton {
        let combos: [(String, String)] = [
            ("^C  中断", "c"),
            ("^D  结束输入 / 退出", "d"),
            ("^Z  挂起", "z"),
            ("^L  清屏", "l"),
            ("^A  行首", "a"),
            ("^E  行尾", "e"),
            ("^K  删到行尾", "k"),
            ("^U  删到行首", "u"),
            ("^W  删除前一个词", "w"),
            ("^R  历史搜索", "r"),
        ]
        let actions = combos.map { title, letter in
            UIAction(title: title) { [weak self] _ in
                guard let scalar = letter.unicodeScalars.first else { return }
                // Ctrl 组合就是把字母的低 5 位取出来:'c' & 0x1f == 0x03
                self?.onSend?([UInt8(scalar.value) & 0x1F])
            }
        }
        let button = makeButton(title: "ctrl", systemImage: nil, action: nil)
        button.menu = UIMenu(title: "Control", children: actions)
        button.showsMenuAsPrimaryAction = true
        return button
    }

    // MARK: - 按钮样式

    private func makeButton(
        title: String?,
        systemImage: String? = nil,
        action: (() -> Void)? = nil
    ) -> UIButton {
        var config = UIButton.Configuration.plain()
        config.title = title
        if let systemImage {
            config.image = UIImage(systemName: systemImage)
            config.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(
                pointSize: 13, weight: .medium
            )
        }
        config.baseForegroundColor = UIColor.label
        config.background.backgroundColor = UIColor.secondarySystemBackground
        config.background.cornerRadius = 8
        config.contentInsets = NSDirectionalEdgeInsets(top: 6, leading: 11, bottom: 6, trailing: 11)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
            var out = incoming
            out.font = UIFont.systemFont(ofSize: 14, weight: .medium)
            return out
        }

        let button = UIButton(configuration: config)
        button.setContentHuggingPriority(.required, for: .horizontal)
        if let action {
            button.addAction(UIAction { _ in action() }, for: .touchUpInside)
        }
        return button
    }
}
