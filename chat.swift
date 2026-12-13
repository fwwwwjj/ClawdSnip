// chat.swift — 玻璃材质的 Claude 对话框（小 Clawd 和图标仍是像素画）
//
//  · 菜单 →「打开对话框」：弹出一个悬浮对话窗口；只会有一个，再点一次就把它叫到最前
//  · 拖标题栏移动，拖四边 / 四角缩放；位置和大小会记住
//  · Enter 发送，Shift+Enter 换行，Esc 停止回复
//  · 可以带图片和文件：点输入框左边的「＋」、把文件拖进窗口、或者 ⌘V 粘贴（截图、复制的文件都行）
//  · 不需要 API 密钥：通过本机的 Claude 命令行（Claude Code）对话，用的是你登录的 Claude 账号
//  · 底板是系统的玻璃材质，气泡、输入框、按钮是半透明的圆角；小 Clawd 和图标仍用 main.swift 里的像素工具手绘，
//    缩放窗口只是重新排版，不拉伸任何图形，所以像素边缘一直是锐利的
//  · 省电：只有等回复、出字的时候才开动画定时器；Claude 的进程每条消息启动一次，回复完就退出
//
// 想换成别的服务？写一个实现 ChatBackend 的类，换掉 ChatController 里的 backend 即可。

import Cocoa
import UniformTypeIdentifiers

// MARK: - 对话后端

struct ChatMessage {
    enum Role: String { case user, assistant }
    var role: Role
    var text: String
    var attachments: [ChatAttachment] = [] // 随这条消息发出的图片 / 文件（只有我发的消息会带）
}

/// 一个附件：图片、PDF，或者能读成文字的文件（文本、代码、Word 文档）。
/// 内容在加进来的时候就读进内存并处理好，之后原文件挪走、删掉都不影响。
struct ChatAttachment {
    enum Kind { case image, pdf, text }

    var name: String
    var kind: Kind
    var mediaType: String   // 图片和 PDF 的类型（image/png、application/pdf…）
    var data: Data          // 发给 Claude 的内容：图片已经按需缩小；文字是 UTF-8
    var thumbnail: NSImage? // 图片的小图，界面上用

    static let maxCount = 10                 // 一条消息最多带几个
    static let maxImageEdge = 2000           // 图片长边超过这么多像素就先缩小（再大 Claude 那边也会缩，白占额度）
    static let maxImageBytes = 3_500_000     // 单张图片的上限（接口限制 5 MB，这里留出编码后的余量）
    static let maxPDFBytes = 10_000_000
    static let maxPDFPages = 100
    static let maxTextBytes = 256_000        // 文字类文件的上限：再长一条消息就把上下文占满了
}

/// 附件加不进来时给人看的原因
struct AttachmentError: Error {
    var message: String
    init(_ message: String) { self.message = message }
}

extension ChatAttachment {
    /// 读一个文件，做成附件；读不了就抛出原因
    static func load(_ url: URL) throws -> ChatAttachment {
        let name = url.lastPathComponent
        let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .contentTypeKey, .fileSizeKey])
        if values?.isDirectory == true { throw AttachmentError("「\(name)」是文件夹，请选里面的文件") }
        let type = values?.contentType ?? UTType(filenameExtension: url.pathExtension)
        let size = values?.fileSize ?? 0
        let ext = url.pathExtension.lowercased()

        if let type, type.conforms(to: .image), !type.conforms(to: .svg) { // SVG 本身是文字，按文本发
            guard size <= 80_000_000, let data = try? Data(contentsOf: url), let a = image(data, name: name) else {
                throw AttachmentError("「\(name)」打不开，可能不是有效的图片")
            }
            return a
        }

        if type?.conforms(to: .pdf) == true {
            guard size <= maxPDFBytes else { throw AttachmentError("「\(name)」太大了（PDF 最大 \(maxPDFBytes / 1_000_000) MB）") }
            guard let data = try? Data(contentsOf: url), let provider = CGDataProvider(data: data as CFData),
                  let doc = CGPDFDocument(provider) else { throw AttachmentError("「\(name)」打不开，可能不是有效的 PDF") }
            if doc.isEncrypted, !doc.isUnlocked { throw AttachmentError("「\(name)」有密码保护，Claude 读不了") }
            if doc.numberOfPages > maxPDFPages { throw AttachmentError("「\(name)」页数太多（最多 \(maxPDFPages) 页）") }
            return ChatAttachment(name: name, kind: .pdf, mediaType: "application/pdf", data: data)
        }

        if ["docx", "doc", "rtf", "odt"].contains(ext) { // Word 一类的文档：取出里面的文字
            guard size <= 50_000_000, let doc = try? NSAttributedString(url: url, options: [:], documentAttributes: nil) else {
                throw AttachmentError("「\(name)」打不开")
            }
            return try text(doc.string, name: name)
        }

        // 其余的看内容：是文字（文本、代码、表格导出的 CSV……）就收下
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw AttachmentError("「\(name)」读不出来") }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: maxTextBytes + 1)) ?? Data()
        let tooLong = data.count > maxTextBytes
        guard let string = decodeText(data, cutOff: tooLong) else {
            let hint = ["xlsx", "xls", "numbers"].contains(ext) ? "表格请先导出成 CSV 或 PDF"
                : ["pptx", "ppt", "key", "pages"].contains(ext) ? "请先导出成 PDF" : "支持图片、PDF、Word 文档、文本和代码"
            throw AttachmentError("「\(name)」读不了：\(hint)")
        }
        if tooLong { throw AttachmentError("「\(name)」太长了（文字最多 \(maxTextBytes / 1000) KB）") }
        return try text(string, name: name)
    }

    /// 把图片数据做成附件：格式常见、尺寸不大的原样发；其余的缩小、转成 PNG（还太大就转 JPEG）
    static func image(_ data: Data, name: String) -> ChatAttachment? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(src) > 0,
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
        let w = props[kCGImagePropertyPixelWidth] as? Int ?? 0, h = props[kCGImagePropertyPixelHeight] as? Int ?? 0
        guard w > 0, h > 0 else { return nil }
        /// 按长边缩到 edge 以内（不会放大），顺便把手机照片的旋转方向摆正
        func scaled(_ edge: Int) -> CGImage? {
            CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: edge,
            ] as CFDictionary)
        }
        guard let small = scaled(360) else { return nil }
        let thumb = NSImage(cgImage: small, size: NSSize(width: small.width, height: small.height))

        let direct = ["public.png": "image/png", "public.jpeg": "image/jpeg",
                      "com.compuserve.gif": "image/gif", "org.webmproject.webp": "image/webp"]
        let upright = (props[kCGImagePropertyOrientation] as? Int ?? 1) == 1
        if let uti = CGImageSourceGetType(src) as String?, let media = direct[uti], upright,
           max(w, h) <= maxImageEdge, data.count <= maxImageBytes {
            return ChatAttachment(name: name, kind: .image, mediaType: media, data: data, thumbnail: thumb)
        }
        var edge = min(max(w, h), maxImageEdge)
        while edge >= 256 {
            guard let img = scaled(edge) else { return nil }
            let rep = NSBitmapImageRep(cgImage: img)
            if let png = rep.representation(using: .png, properties: [:]), png.count <= maxImageBytes {
                return ChatAttachment(name: name, kind: .image, mediaType: "image/png", data: png, thumbnail: thumb)
            }
            if let jpeg = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.85, .fallbackBackgroundColor: NSColor.white]),
               jpeg.count <= maxImageBytes {
                return ChatAttachment(name: name, kind: .image, mediaType: "image/jpeg", data: jpeg, thumbnail: thumb)
            }
            edge = edge * 3 / 4
        }
        return nil
    }

    /// 把一段文字做成附件
    static func text(_ string: String, name: String) throws -> ChatAttachment {
        let data = Data(string.utf8)
        if string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { throw AttachmentError("「\(name)」里没有文字内容") }
        if data.count > maxTextBytes { throw AttachmentError("「\(name)」太长了（文字最多 \(maxTextBytes / 1000) KB）") }
        return ChatAttachment(name: name, kind: .text, mediaType: "text/plain", data: data)
    }

    /// 看一段数据是不是文字：先按 UTF-8，再按常见的中文、西文编码试；二进制文件返回 nil。
    /// cutOff：数据只是文件的开头一段（末尾可能正好切在一个字中间）
    static func decodeText(_ data: Data, cutOff: Bool = false) -> String? {
        if data.isEmpty { return "" }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return String(data: data, encoding: .utf16) }
        if data.contains(0) { return nil }
        if let s = String(data: data, encoding: .utf8) { return s }
        if cutOff { // 切在多字节的字中间时 UTF-8 会整体解不出来：去掉末尾几个字节再试
            for cut in 1...3 where data.count > cut {
                if let s = String(data: data.dropLast(cut), encoding: .utf8) { return s }
            }
        }
        let gb18030 = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        var converted: NSString?
        let found = NSString.stringEncoding(for: data, encodingOptions: [
            .suggestedEncodingsKey: [gb18030, String.Encoding.windowsCP1252.rawValue],
            .useOnlySuggestedEncodingsKey: true,
            .allowLossyKey: false,
        ], convertedString: &converted, usedLossyConversion: nil)
        return found == 0 ? nil : converted as String?
    }

    // MARK: 剪贴板 / 拖放

    private static let imageTypes: [NSPasteboard.PasteboardType] = [.png, NSPasteboard.PasteboardType("public.jpeg"), .tiff]

    /// 窗口登记接收的拖放类型：文件、别的 App 答应稍后给的文件（比如从「照片」里拖出来的）、图片数据
    static var dragTypes: [NSPasteboard.PasteboardType] {
        [.fileURL] + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) } + imageTypes
    }

    static func fileURLs(in pb: NSPasteboard) -> [URL] {
        (pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }

    /// 剪贴板里直接带着的图片（截图、从网页复制的图）。
    /// 同时带着富文本的不算：从 Word、Excel 里复制文字时会附带一张“长相图”，那时人要的是文字。
    static func imageData(in pb: NSPasteboard) -> Data? {
        guard pb.availableType(from: [.rtf, .rtfd]) == nil else { return nil }
        for type in imageTypes {
            if let data = pb.data(forType: type), !data.isEmpty { return data }
        }
        return nil
    }

    /// 这块剪贴板 / 这次拖放里有没有能当附件的东西
    static func canAttach(_ pb: NSPasteboard, promises: Bool) -> Bool {
        if pb.canReadObject(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) { return true }
        if promises, pb.canReadObject(forClasses: [NSFilePromiseReceiver.self], options: nil) { return true }
        return pb.availableType(from: imageTypes) != nil && pb.availableType(from: [.rtf, .rtfd]) == nil
    }
}

/// 回复失败时给人看的说明；fix 是可选的补救按钮（比如「去登录」）
struct ChatFailure {
    var message: String
    var fix: (label: String, run: () -> Void)?
}

@MainActor
protocol ChatBackend: AnyObject {
    /// 显示在标题栏里的名字
    var name: String { get }
    /// history 一定是 user / assistant 交替、以 user 结尾（多轮对话的全部上下文）；我发的消息可能带着附件。
    /// 回复一小段一小段地交给 onDelta；最后调一次 onFinish：成功传 nil，失败传 ChatFailure。
    func send(_ history: [ChatMessage], onDelta: @escaping (String) -> Void, onFinish: @escaping (ChatFailure?) -> Void)
    /// 中途停止；停止之后不要再调 onDelta / onFinish
    func cancel()
    /// 清空对话：忘掉之前的上下文
    func reset()
}

/// 本机的 Claude 命令行（Claude Code）：Claude 桌面版自带一份，也可以是单独安装的
enum ClaudeCLI {
    /// 命令行的工作目录：对话记录按它归档，也不会读到别的项目里的配置
    static var workDir: URL {
        let dir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ClawdSnip/chat", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// 依次找：自己指定的（defaults write local.fwj.ClawdSnip claudePath …）→ 单独安装的 → Claude 桌面版自带的最新一份
    static func locate() -> URL? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        var candidates: [URL] = []
        if let custom = UserDefaults.standard.string(forKey: "claudePath"), !custom.isEmpty {
            candidates.append(URL(fileURLWithPath: (custom as NSString).expandingTildeInPath))
        }
        candidates += [".local/bin/claude", ".claude/local/claude"].map { home.appendingPathComponent($0) }
        candidates += ["/opt/homebrew/bin/claude", "/usr/local/bin/claude"].map { URL(fileURLWithPath: $0) }
        // 桌面版自带的在 …/claude-code/<版本>/<构建>/claude.app 里，版本号会随更新变化
        let base = home.appendingPathComponent("Library/Application Support/Claude/claude-code", isDirectory: true)
        let versions = ((try? fm.contentsOfDirectory(atPath: base.path)) ?? [])
            .sorted { $0.compare($1, options: .numeric) == .orderedDescending }
        for v in versions {
            let dir = base.appendingPathComponent(v, isDirectory: true)
            for build in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
                candidates.append(dir.appendingPathComponent(build).appendingPathComponent("claude.app/Contents/MacOS/claude"))
            }
        }
        return candidates.first { fm.isExecutableFile(atPath: $0.path) }
    }

    /// 打开终端跑官方的登录流程（只有本人能登录；登录一次，之后一直有效）
    static func openLogin() {
        guard let cli = locate() else { return }
        let quoted = "'" + cli.path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let script = workDir.appendingPathComponent("登录 Claude.command")
        let text = """
        #!/bin/zsh
        clear
        echo "ClawdSnip：登录 Claude（只需要一次）"
        echo
        \(quoted) auth login
        echo
        echo "登录完成后可以关掉这个窗口，回到对话框点「重试」。"

        """
        do {
            try text.write(to: script, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
            NSWorkspace.shared.open(script)
        } catch {
            NSSound.beep()
        }
    }
}

/// 把一块块读到的数据切成一行行（命令行每行输出一个 JSON）
final class LineBuffer: @unchecked Sendable {
    private var pending = Data()

    func feed(_ data: Data) -> [Data] {
        pending.append(data)
        guard let lastNewline = pending.lastIndex(of: 0x0A) else { return [] }
        let lines = pending[..<lastNewline].split(separator: 0x0A).map { Data($0) }
        pending = Data(pending[pending.index(after: lastNewline)...])
        return lines
    }
}

/// 和 Claude 对话：每条消息启动一次 `claude -p`，逐行读它的流式输出；多轮对话靠 --resume 接上同一个会话。
/// 接不上（比如第一条就被停掉、记录被清理）时另起一个会话，并把之前的对话记录一起带过去。
@MainActor
final class ClaudeBackend: ChatBackend {
    let name = "Claude"

    private static let systemPrompt = """
    You are Claude, chatting with the user in ClawdSnip, a small floating chat window on their Mac. \
    This is a plain conversation: you have no tools here, so you cannot open files on your own, run code or browse the web. \
    The user can attach images, PDFs and text files to a message; those arrive inside the message itself and you can read them directly. \
    The window shows your reply as plain text, so avoid Markdown formatting such as headings, bold markers, \
    bullet symbols and tables; when you share code, a fenced code block is fine. \
    The window is small: keep replies short and conversational unless the user asks for depth. \
    Reply in the language the user writes in.
    """

    private var process: Process?
    private var sessionID: String?       // 命令行那边的会话；有它就用 --resume 接着聊
    private var provisionalID: String?   // 这一轮刚开的会话，成功（或已经出字）才算数
    private var run = 0                  // 每次启动加一；旧进程迟到的输出一律不理
    private var resuming = false
    private var finished = true
    private var gotText = false
    private var stderrText = ""
    private var history: [ChatMessage] = []
    private var onDelta: ((String) -> Void)?
    private var onFinish: ((ChatFailure?) -> Void)?

    init() {
        signal(SIGPIPE, SIG_IGN) // 往已经退出的进程里写东西时，报错就好，别把整个 App 带走
    }

    func send(_ history: [ChatMessage], onDelta: @escaping (String) -> Void, onFinish: @escaping (ChatFailure?) -> Void) {
        cancel()
        self.history = history
        self.onDelta = onDelta
        self.onFinish = onFinish
        start()
    }

    func cancel() {
        run += 1
        if let process, process.isRunning, !finished { process.terminate() }
        process = nil
        if !finished, gotText, let provisionalID { sessionID = provisionalID } // 停下时已经出字：这一轮记在会话里了
        provisionalID = nil
        finished = true
        onDelta = nil
        onFinish = nil
    }

    func reset() {
        cancel()
        sessionID = nil
    }

    private func start() {
        run += 1
        let id = run
        finished = false
        gotText = false
        stderrText = ""
        provisionalID = nil
        resuming = sessionID != nil

        guard let cli = ClaudeCLI.locate() else {
            DispatchQueue.main.async { [weak self] in
                guard let self, id == self.run else { return }
                self.finish(ChatFailure(message: "没找到 Claude 命令行。请先安装并打开一次 Claude 桌面版（它自带一份），或者单独安装 Claude Code。"))
            }
            return
        }

        var args = ["-p", "--input-format", "stream-json", "--output-format", "stream-json", "--verbose",
                    "--include-partial-messages", "--tools", "", "--strict-mcp-config", "--disable-slash-commands",
                    "--system-prompt", Self.systemPrompt]
        if let sessionID { args += ["--resume", sessionID] }
        let prompt = Self.payload(resuming ? Array(history.suffix(1)) : history)

        let p = Process()
        p.executableURL = cli
        p.arguments = args
        p.currentDirectoryURL = ClaudeCLI.workDir
        var env = ProcessInfo.processInfo.environment
        for key in env.keys where key.hasPrefix("CLAUDE") && key != "CLAUDE_CONFIG_DIR" {
            env[key] = nil // 从别的 Claude 会话里启动 ClawdSnip 时会带着那边的环境变量，去掉免得串台
        }
        p.environment = env
        let stdin = Pipe(), stdout = Pipe(), stderr = Pipe()
        p.standardInput = stdin
        p.standardOutput = stdout
        p.standardError = stderr

        let buffer = LineBuffer()
        stdout.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { // 输出读完了：等它退出，再收尾
                handle.readabilityHandler = nil
                p.waitUntilExit()
                let status = p.terminationStatus
                DispatchQueue.main.async { self?.ended(id, status: status) }
                return
            }
            let lines = buffer.feed(data)
            if !lines.isEmpty { DispatchQueue.main.async { self?.received(id, lines) } }
        }
        stderr.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            if data.isEmpty { handle.readabilityHandler = nil; return }
            let text = String(decoding: data, as: UTF8.self)
            DispatchQueue.main.async { self?.complained(id, text) }
        }

        do {
            try p.run()
        } catch {
            stdout.fileHandleForReading.readabilityHandler = nil
            stderr.fileHandleForReading.readabilityHandler = nil
            DispatchQueue.main.async { [weak self] in
                guard let self, id == self.run else { return }
                self.finish(ChatFailure(message: "启动 Claude 失败：\(error.localizedDescription)"))
            }
            return
        }
        process = p

        // 这条消息从标准输入送进去（不走命令行参数，长短、引号都不用操心；带图片时有好几 MB）
        let input = stdin.fileHandleForWriting
        DispatchQueue.global(qos: .userInitiated).async {
            try? input.write(contentsOf: prompt)
            try? input.close()
        }
    }

    /// 送给命令行的一行 JSON：一条「我」的消息，内容是一串文字块 / 图片块 / 文档块。
    /// 只有一条消息时就是它本身；新开会话要带上之前聊过的内容时，把整段对话记录排进同一条消息里。
    private static func payload(_ messages: [ChatMessage]) -> Data {
        var blocks: [[String: Any]] = []
        var text = "" // 连着的文字攒成一块
        func flush() {
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { blocks.append(["type": "text", "text": text]) }
            text = ""
        }
        func add(_ m: ChatMessage) {
            for a in m.attachments {
                switch a.kind {
                case .text:
                    let name = a.name.replacingOccurrences(of: "\"", with: "'")
                    text += "<attachment name=\"\(name)\">\n\(String(decoding: a.data, as: UTF8.self))\n</attachment>\n\n"
                case .image, .pdf:
                    text += "（附件：\(a.name)）\n"
                    flush()
                    let source: [String: Any] = ["type": "base64", "media_type": a.mediaType, "data": a.data.base64EncodedString()]
                    blocks.append(["type": a.kind == .image ? "image" : "document", "source": source])
                }
            }
            text += m.text
        }
        if messages.count > 1 {
            text = "（下面是我们之前的对话记录，请接着聊。）\n\n"
            for m in messages {
                text += m.role == .user ? "【我】\n" : "【Claude】\n"
                add(m)
                text += "\n\n"
            }
        } else if let only = messages.first {
            add(only)
        }
        flush()
        if blocks.isEmpty { blocks.append(["type": "text", "text": "（空消息）"]) } // 接口不收空内容
        let line: [String: Any] = ["type": "user", "message": ["role": "user", "content": blocks] as [String: Any]]
        var data = (try? JSONSerialization.data(withJSONObject: line)) ?? Data()
        data.append(0x0A)
        return data
    }

    private func received(_ id: Int, _ lines: [Data]) {
        guard id == run, !finished else { return }
        var chunk = "" // 一批里的字攒在一起交出去，界面少排几次版
        for line in lines {
            guard let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                  let type = obj["type"] as? String else { continue }
            switch type {
            case "system":
                if obj["subtype"] as? String == "init" { provisionalID = obj["session_id"] as? String }
            case "stream_event":
                if let event = obj["event"] as? [String: Any], event["type"] as? String == "content_block_delta",
                   let delta = event["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                   let text = delta["text"] as? String {
                    chunk += text
                }
            case "result":
                if !chunk.isEmpty { gotText = true; onDelta?(chunk); chunk = "" }
                let text = (obj["result"] as? String) ?? (obj["errors"] as? [String])?.joined(separator: "\n") ?? ""
                if obj["is_error"] as? Bool == true {
                    failed(text)
                } else {
                    if let sid = obj["session_id"] as? String { sessionID = sid }
                    if !gotText, !text.isEmpty { onDelta?(text) } // 没有逐字事件时，整段一次给出
                    finish(nil)
                }
                return
            default:
                break
            }
        }
        if !chunk.isEmpty { gotText = true; onDelta?(chunk) }
    }

    private func complained(_ id: Int, _ text: String) {
        guard id == run else { return }
        stderrText = String((stderrText + text).suffix(2000))
    }

    private func ended(_ id: Int, status: Int32) {
        guard id == run else { return }
        process = nil
        if !finished { failed(stderrText.isEmpty ? "Claude 意外退出了（代码 \(status)）" : stderrText) } // 没等到结果就退出
    }

    private func failed(_ raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let all = text + "\n" + stderrText
        if resuming, all.contains("No conversation found") { // 原来的会话接不上了：另起一个，带上对话记录
            sessionID = nil
            start()
            return
        }
        if all.localizedCaseInsensitiveContains("not logged in") || all.contains("/login") {
            finish(ChatFailure(message: "还没有登录 Claude。点「去登录」，在弹出的终端里按提示用你的 Claude 账号登录；完成后回到这里点「重试」。",
                               fix: (label: "去登录", run: { ClaudeCLI.openLogin() })))
        } else {
            finish(ChatFailure(message: text.isEmpty ? "Claude 没有给出回复" : "Claude 那边出错了：\(text)"))
        }
    }

    private func finish(_ failure: ChatFailure?) {
        guard !finished else { return }
        finished = true
        provisionalID = nil
        let done = onFinish
        onDelta = nil
        onFinish = nil
        done?(failure)
    }
}


// MARK: - 样式

enum ChatStyle {
    static let minSize = NSSize(width: 320, height: 300)
    static let defaultSize = NSSize(width: 400, height: 520)
    static let edge: CGFloat = 6       // 四边留给拖拽缩放的宽度
    static let corner: CGFloat = 18    // 四角的缩放热区
    static let radius: CGFloat = 20    // 玻璃底板的圆角
    static let titleH: CGFloat = 42
    static let pad: CGFloat = 12
    static let lineSpacing: CGFloat = 3
    static let font = NSFont.systemFont(ofSize: 13)
    static let titleFont = NSFont.systemFont(ofSize: 13, weight: .semibold)

    // 玻璃上用的颜色：字用 Clawd 菜单里那种暖白，其余都是半透明的白，让底下的玻璃透出来
    static let dim = Palette.text.withAlphaComponent(0.5)       // 次要文字、图标
    static let line = NSColor.white.withAlphaComponent(0.10)    // 细线、描边
    static let fill = NSColor.white.withAlphaComponent(0.11)    // 我的气泡、输入框、灰掉的按钮
    static let fillHot = NSColor.white.withAlphaComponent(0.20) // 鼠标悬停
    static let error = Palette.rgb(236, 106, 94)

    static func attrs(_ color: NSColor) -> [NSAttributedString.Key: Any] {
        let p = NSMutableParagraphStyle()
        p.lineSpacing = lineSpacing
        let shadow = NSShadow() // 玻璃很透，后面是浅色内容时，给字垫一点点影子才看得清
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.shadowBlurRadius = 2
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        return [.font: font, .foregroundColor: color, .paragraphStyle: p, .shadow: shadow]
    }

    /// 圆角矩形（半径不超过高度的一半，矮的时候自然变成胶囊）
    static func rounded(_ r: NSRect, radius: CGFloat) -> NSBezierPath {
        let rad = min(radius, r.height / 2, r.width / 2)
        return NSBezierPath(roundedRect: r, xRadius: rad, yRadius: rad)
    }
}

extension Icons { // 对话框里的 7×7 像素图标
    static let clear = ["..###..", "#######", ".#...#.", ".#.#.#.", ".#.#.#.", ".#...#.", ".#####."]
    static let send = ["...#...", "..###..", ".#.#.#.", "#..#..#", "...#...", "...#...", "...#..."]
    static let stop = [".......", ".#####.", ".#####.", ".#####.", ".#####.", ".#####.", "......."]
    static let grip = [".......", "......#", ".......", "....#.#", ".......", "..#.#.#", "......."]
    static let plus = ["...#...", "...#...", "...#...", "#######", "...#...", "...#...", "...#..."]
    static let file = [".####..", ".#..##.", ".#...#.", ".#...#.", ".#...#.", ".#...#.", ".#####."]
}

/// 一排排地摆小块：一行放不下就换行。返回每块的位置和总高度；alignRight 时每一行都靠右
func flowLayout(_ sizes: [NSSize], maxWidth: CGFloat, gap: CGFloat, alignRight: Bool = false) -> (frames: [NSRect], height: CGFloat) {
    var frames: [NSRect] = []
    var x: CGFloat = 0, y: CGFloat = 0, rowH: CGFloat = 0, rowStart = 0
    func closeRow(_ end: Int) {
        guard alignRight, end > rowStart else { return }
        let shift = maxWidth - (x - gap)
        for i in rowStart..<end { frames[i].origin.x += shift }
    }
    for (i, s) in sizes.enumerated() {
        if x > 0, x + s.width > maxWidth {
            closeRow(i)
            x = 0
            y += rowH + gap
            rowH = 0
            rowStart = i
        }
        frames.append(NSRect(x: x, y: y, width: s.width, height: s.height))
        x += s.width + gap
        rowH = max(rowH, s.height)
    }
    closeRow(sizes.count)
    return (frames, sizes.isEmpty ? 0 : y + rowH)
}

extension Prefs {
    /// 对话框上次的位置和大小
    static var chatFrame: NSRect? {
        get { UserDefaults.standard.string(forKey: "chatFrame").map(NSRectFromString) }
        set { UserDefaults.standard.set(newValue.map(NSStringFromRect), forKey: "chatFrame") }
    }
}

// MARK: - 小控件

/// 玻璃上的圆按钮 / 胶囊按钮，里面是像素图标或文字。
/// plain：平时透明，悬停时浮出一块浅色；accent：Clawd 橙的实心按钮；soft：浅色的次要按钮
final class GlassButton: NSView {
    enum Look { case plain, accent, soft }
    static let iconUnit: CGFloat = 1.5

    var icon: [String] { didSet { if icon != oldValue { needsDisplay = true } } }
    var unit = GlassButton.iconUnit // 图标的一个像素格画多大
    let label: String
    let look: Look
    var isEnabled = true { didSet { if isEnabled != oldValue { needsDisplay = true } } }
    var onClick: (() -> Void)?
    private var hot = false { didSet { if hot != oldValue { needsDisplay = true } } }
    private var pressed = false { didSet { if pressed != oldValue { needsDisplay = true } } }

    init(icon: [String] = [], label: String = "", look: Look = .plain) {
        self.icon = icon
        self.label = label
        self.look = look
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    private func text(_ color: NSColor) -> NSAttributedString {
        NSAttributedString(string: label, attributes: [.font: NSFont.systemFont(ofSize: 12, weight: .medium), .foregroundColor: color])
    }

    private var contentWidth: CGFloat {
        var w: CGFloat = 0
        if !icon.isEmpty { w += 7 * unit }
        if !label.isEmpty { w += ceil(text(Palette.text).size().width) + (icon.isEmpty ? 0 : 5) }
        return w
    }

    var fittingWidth: CGFloat { ceil(contentWidth) + 24 }

    /// 窗口收起时鼠标还停在按钮上，系统不会送“离开”事件，手动复位
    func resetHover() { hot = false; pressed = false }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hot = true }
    override func mouseExited(with event: NSEvent) { hot = false; pressed = false }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        let inside = bounds.contains(convert(event.locationInWindow, from: nil))
        let fire = pressed && inside && isEnabled
        pressed = false
        if fire { onClick?() }
    }

    override func draw(_ dirtyRect: NSRect) {
        let active = isEnabled && hot
        let shape = ChatStyle.rounded(bounds, radius: bounds.height / 2)
        let fg: NSColor
        switch look {
        case .plain:
            if active { (pressed ? ChatStyle.fill : ChatStyle.fillHot).setFill(); shape.fill() }
            fg = isEnabled ? Palette.text : ChatStyle.dim.withAlphaComponent(0.3)
        case .accent:
            if isEnabled {
                Palette.accent.setFill()
                shape.fill()
                if active { NSColor.white.withAlphaComponent(pressed ? 0.08 : 0.18).setFill(); shape.fill() }
            } else {
                ChatStyle.fill.setFill()
                shape.fill()
            }
            fg = isEnabled ? Palette.ink : ChatStyle.dim.withAlphaComponent(0.4)
        case .soft:
            (active ? ChatStyle.fillHot : ChatStyle.fill).setFill()
            shape.fill()
            fg = Palette.text
        }
        var x = snapHalf((bounds.width - contentWidth) / 2)
        if !icon.isEmpty {
            drawPixels(icon, at: NSPoint(x: x, y: snapHalf(bounds.midY - 3.5 * unit)), unit: unit, color: fg)
            x += 7 * unit + 5
        }
        if !label.isEmpty {
            let s = text(fg)
            s.draw(at: NSPoint(x: x, y: bounds.midY - s.size().height / 2))
        }
    }
}

/// 细细的滚动条：没有轨道，只有一根半透明的圆头滑块；内容没超出时什么都不画
final class ThinScroller: NSScroller {
    override class var isCompatibleWithOverlayScrollers: Bool { false }
    override class func scrollerWidth(for controlSize: NSControl.ControlSize, scrollerStyle: NSScroller.Style) -> CGFloat { 8 }

    private var hot = false { didSet { if hot != oldValue { needsDisplay = true } } }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseEntered(with event: NSEvent) { hot = true }
    override func mouseExited(with event: NSEvent) { hot = false }

    override func draw(_ dirtyRect: NSRect) {
        guard isEnabled, knobProportion < 0.999 else { return }
        let k = rect(for: .knob)
        let knob = NSRect(x: bounds.midX - 2, y: k.minY + 2, width: 4, height: max(16, k.height - 4))
        NSColor.white.withAlphaComponent(hot ? 0.45 : 0.25).setFill()
        ChatStyle.rounded(knob, radius: 2).fill()
    }
}

/// 文字视图的共同底子：TextKit 1（好量高度）、透明背景、不弹系统右键菜单
class ChatTextView: NSTextView {
    override func menu(for event: NSEvent) -> NSMenu? { nil }

    func setUp(color: NSColor) {
        drawsBackground = false
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        font = ChatStyle.font
        textColor = color
        insertionPointColor = Palette.accent
        typingAttributes = ChatStyle.attrs(color)
        selectedTextAttributes = [.backgroundColor: Palette.accent.withAlphaComponent(0.45)]
        textContainerInset = .zero
        textContainer?.lineFragmentPadding = 0
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        smartInsertDeleteEnabled = false
    }
}

// MARK: - 附件的样子

/// 一个附件的小块。两种样子：
/// · 小条（输入框上方等着发出去的、聊天记录里的文件）：缩略图或像素文件图标 + 文件名，可以带一个 ✕
/// · 小图（聊天记录里的图片）：直接显示成一张圆角缩略图
final class AttachmentView: NSView {
    static let chipH: CGFloat = 30
    static let tileH: CGFloat = 76

    let item: ChatAttachment
    let isTile: Bool // 显示成小图（否则是小条）
    private var removeButton: GlassButton?

    init(_ item: ChatAttachment, asTile: Bool = false, onRemove: (() -> Void)? = nil) {
        self.item = item
        isTile = asTile && item.thumbnail != nil
        super.init(frame: .zero)
        toolTip = item.name
        if let onRemove {
            let b = GlassButton(icon: Icons.quit)
            b.unit = 1
            b.toolTip = "移除"
            b.onClick = onRemove
            addSubview(b)
            removeButton = b
        }
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    private var name: NSAttributedString {
        let p = NSMutableParagraphStyle()
        p.lineBreakMode = .byTruncatingMiddle
        return NSAttributedString(string: item.name, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: Palette.text,
                                                                  .paragraphStyle: p])
    }

    /// 自己想占多大（不超过 maxWidth）
    func fittingSize(maxWidth: CGFloat) -> NSSize {
        if isTile, let t = item.thumbnail {
            let w = (Self.tileH * t.size.width / max(1, t.size.height)).rounded()
            return NSSize(width: min(max(w, 48), min(maxWidth, 180)), height: Self.tileH)
        }
        let w = 6 + 20 + 6 + min(ceil(name.size().width) + 1, 132) + (removeButton == nil ? 10 : 2 + 20 + 4)
        return NSSize(width: min(w, maxWidth), height: Self.chipH)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        removeButton?.frame = NSRect(x: bounds.width - 24, y: (bounds.height - 20) / 2, width: 20, height: 20)
    }

    override func draw(_ dirtyRect: NSRect) {
        if isTile, let t = item.thumbnail {
            NSGraphicsContext.saveGraphicsState()
            ChatStyle.rounded(bounds, radius: 10).addClip()
            Self.fill(t, in: bounds)
            NSGraphicsContext.restoreGraphicsState()
            let edge = ChatStyle.rounded(bounds.insetBy(dx: 0.5, dy: 0.5), radius: 10)
            ChatStyle.line.setStroke()
            edge.lineWidth = 1
            edge.stroke()
            return
        }
        ChatStyle.fill.setFill()
        ChatStyle.rounded(bounds, radius: 9).fill()
        let box = NSRect(x: 6, y: (bounds.height - 20) / 2, width: 20, height: 20)
        if let t = item.thumbnail {
            NSGraphicsContext.saveGraphicsState()
            ChatStyle.rounded(box, radius: 5).addClip()
            Self.fill(t, in: box)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            drawPixels(Icons.file, at: NSPoint(x: box.minX + 3, y: box.minY + 3), unit: 2,
                       color: item.kind == .pdf ? Palette.accent : ChatStyle.dim)
        }
        let s = name
        let h = ceil(s.size().height)
        let room = bounds.width - box.maxX - 6 - (removeButton == nil ? 10 : 26)
        s.draw(in: NSRect(x: box.maxX + 6, y: (bounds.height - h) / 2, width: max(0, room), height: h))
    }

    /// 把图片铺满一个框：等比放大到盖住，多出来的裁掉
    static func fill(_ image: NSImage, in r: NSRect) {
        let s = image.size
        guard s.width > 0, s.height > 0, r.width > 0, r.height > 0 else { return }
        let scale = max(r.width / s.width, r.height / s.height)
        let from = NSRect(x: (s.width - r.width / scale) / 2, y: (s.height - r.height / scale) / 2,
                          width: r.width / scale, height: r.height / scale)
        image.draw(in: r, from: from, operation: .sourceOver, fraction: 1, respectFlipped: true,
                   hints: [.interpolation: NSNumber(value: NSImageInterpolation.high.rawValue)])
    }
}

/// 输入框上方的一条：等着随下一条消息发出去的附件，以及附件加不进来时的一句提示
final class AttachmentTray: NSView {
    private var chips: [AttachmentView] = []
    private var noticeRect = NSRect.zero
    var notice = "" { didSet { if notice != oldValue { needsDisplay = true } } }

    override var isFlipped: Bool { true }

    func show(_ items: [ChatAttachment], onRemove: @escaping (Int) -> Void) {
        chips.forEach { $0.removeFromSuperview() }
        chips = items.enumerated().map { i, item in
            let v = AttachmentView(item, onRemove: { onRemove(i) })
            addSubview(v)
            return v
        }
    }

    private var noticeText: NSAttributedString { NSAttributedString(string: notice, attributes: ChatStyle.attrs(ChatStyle.error)) }

    /// 按给定宽度排好，返回需要的高度（什么都没有时是 0）
    func layout(width: CGFloat) -> CGFloat {
        let flow = flowLayout(chips.map { $0.fittingSize(maxWidth: width) }, maxWidth: width, gap: 6)
        for (chip, f) in zip(chips, flow.frames) { chip.frame = f }
        var h = flow.height
        noticeRect = .zero
        if !notice.isEmpty {
            let room = max(40, width - 8)
            let nh = ceil(noticeText.boundingRect(with: NSSize(width: room, height: .greatestFiniteMagnitude),
                                                  options: [.usesLineFragmentOrigin, .usesFontLeading]).height)
            noticeRect = NSRect(x: 4, y: h + (h > 0 ? 6 : 0), width: room, height: nh)
            h = noticeRect.maxY
        }
        return h
    }

    override func draw(_ dirtyRect: NSRect) {
        if !notice.isEmpty { noticeText.draw(with: noticeRect, options: [.usesLineFragmentOrigin, .usesFontLeading]) }
    }
}

// MARK: - 消息与列表

/// 一条消息占一整行。我的：靠右的浅色圆角气泡，带的图片和文件排在气泡上面；
/// Claude 的：靠左直接写在玻璃上，前面站着像素小 Clawd；报错：靠左的红框，下面带按钮。
final class BubbleView: NSView {
    enum Kind { case user, assistant, error }
    enum Phase { case done, waiting, streaming }

    static let lineH = ceil(NSLayoutManager().defaultLineHeight(for: ChatStyle.font))

    let kind: Kind
    var phase: Phase { didSet { if phase != oldValue { dirty = true; needsDisplay = true } } }
    /// 动画帧（只在等回复 / 出字时由对话框的定时器推进）
    var tick = 0 { didSet { if phase != .done { cursor.isHidden = phase != .streaming || (tick / 3) % 2 == 1; needsDisplay = true } } }
    /// 气泡底下的一排按钮（报错时的「去登录」「重试」）
    var actions: [(label: String, run: () -> Void)] = [] {
        didSet {
            buttons.forEach { $0.removeFromSuperview() }
            buttons = actions.enumerated().map { i, action in
                let b = GlassButton(label: action.label, look: i == 0 ? .accent : .soft)
                b.onClick = action.run
                addSubview(b)
                return b
            }
            dirty = true
        }
    }

    private let textView = ChatTextView(usingTextLayoutManager: false)
    private let cursor = FillView() // 出字时跟在末尾的方块光标
    private(set) var buttons: [GlassButton] = []
    private(set) var chips: [AttachmentView] = [] // 随这条消息发出的图片 / 文件
    private var bubble = NSRect.zero
    private var padH: CGFloat { kind == .assistant ? 0 : 12 }
    private var padV: CGFloat { kind == .user ? 7 : (kind == .error ? 10 : 3) }
    private var dirty = true
    private var laidWidth: CGFloat = -1
    private var laidHeight: CGFloat = 0

    init(kind: Kind, text: String = "", phase: Phase = .done, attachments: [ChatAttachment] = []) {
        self.kind = kind
        self.phase = phase
        super.init(frame: .zero)
        chips = attachments.map { AttachmentView($0, asTile: true) }
        chips.forEach(addSubview)
        textView.setUp(color: Palette.text)
        textView.isEditable = false
        textView.isSelectable = true
        textView.isVerticallyResizable = false
        textView.isHorizontallyResizable = false
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.heightTracksTextView = false
        addSubview(textView)
        cursor.color = Palette.accent
        cursor.isHidden = true
        addSubview(cursor)
        append(text)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    var text: String { textView.string }

    func append(_ piece: String) {
        guard !piece.isEmpty else { return }
        textView.textStorage?.append(NSAttributedString(string: piece, attributes: textView.typingAttributes))
        dirty = true
    }

    /// 按给定的行宽排好气泡、文字、光标、按钮，返回这一行的高度
    func layout(width: CGFloat) -> CGFloat {
        if !dirty, width == laidWidth { return laidHeight }
        guard let lm = textView.layoutManager, let tc = textView.textContainer else { return 0 }
        let left: CGFloat = kind == .user ? 52 : 6 + 18 + 10 // Claude 这边：左边留给小 Clawd
        let right: CGFloat = kind == .user ? 6 : 14

        // 附件排在最上面（我的消息：一行行靠右）
        var top: CGFloat = 0
        if !chips.isEmpty {
            let room = max(60, width - left - right)
            for group in [chips.filter { $0.isTile }, chips.filter { !$0.isTile }] where !group.isEmpty { // 图片一组，文件一组
                let flow = flowLayout(group.map { $0.fittingSize(maxWidth: room) }, maxWidth: room, gap: 6, alignRight: kind == .user)
                for (chip, f) in zip(group, flow.frames) { chip.frame = f.offsetBy(dx: left, dy: top) }
                top += flow.height + 6
            }
            top -= 6
            if text.isEmpty, buttons.isEmpty, phase == .done { // 只有附件、没有字：不画气泡
                bubble = .zero
                textView.isHidden = true
                cursor.isHidden = true
                laidWidth = width
                laidHeight = top
                dirty = false
                needsDisplay = true
                return top
            }
            top += 6
        }

        let maxText = max(60, width - left - right - padH * 2)
        tc.size = NSSize(width: maxText, height: .greatestFiniteMagnitude)
        lm.ensureLayout(for: tc)
        // 文字多宽多高直接量字符串（刚放进窗口时 usedRect 会把整行宽度都算上，气泡就收不窄了）
        let used = (textView.textStorage ?? NSTextStorage()).boundingRect(
            with: NSSize(width: maxText, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading])
        var tw = ceil(used.width), th = max(Self.lineH, ceil(used.height))
        switch phase {
        case .waiting: tw = 21 // 三个点
        case .streaming: tw = min(maxText, tw + 8) // 给光标留位置
        case .done: break
        }
        var bh = th + padV * 2
        if !buttons.isEmpty {
            var x = left + padH
            for b in buttons {
                b.frame = NSRect(x: x, y: top + padV + th + 8, width: b.fittingWidth, height: 24)
                x = b.frame.maxX + 6
            }
            tw = max(tw, x - 6 - left - padH)
            bh += 8 + 24
        }
        let bw = tw + padH * 2
        bubble = NSRect(x: kind == .user ? width - right - bw : left, y: top, width: bw, height: bh)
        textView.isHidden = phase == .waiting
        textView.frame = NSRect(x: bubble.minX + padH, y: top + padV, width: tw, height: th)

        // 光标跟在最后一个字后面
        var at = NSPoint.zero
        if lm.extraLineFragmentTextContainer != nil {
            at = lm.extraLineFragmentRect.origin
        } else if lm.numberOfGlyphs > 0 {
            let last = lm.numberOfGlyphs - 1
            let r = lm.boundingRect(forGlyphRange: NSRange(location: last, length: 1), in: tc)
            at = NSPoint(x: r.maxX + 1, y: lm.lineFragmentRect(forGlyphAt: last, effectiveRange: nil).minY)
        }
        cursor.frame = NSRect(x: textView.frame.minX + ceil(at.x), y: textView.frame.minY + at.y + 1, width: 6, height: Self.lineH - 3)
        cursor.isHidden = phase != .streaming

        laidWidth = width
        laidHeight = top + bh
        dirty = false
        needsDisplay = true
        return top + bh
    }

    override func draw(_ dirtyRect: NSRect) {
        switch kind {
        case .user:
            guard !bubble.isEmpty else { return } // 只发了附件，没有字
            ChatStyle.fill.setFill()
            ChatStyle.rounded(bubble, radius: 15).fill()
        case .assistant:
            break
        case .error:
            let shape = ChatStyle.rounded(bubble.insetBy(dx: 0.5, dy: 0.5), radius: 14)
            ChatStyle.error.withAlphaComponent(0.14).setFill()
            shape.fill()
            ChatStyle.error.withAlphaComponent(0.6).setStroke()
            shape.lineWidth = 1
            shape.stroke()
        }
        if kind != .user { // 小 Clawd：等回复、出字时原地踏步；报错时睁大眼睛
            var pose = Pose(face: kind == .error ? .surprised : .normal)
            if phase != .done { pose.legs = 1 + (tick / 2) % 2 }
            drawClawd(at: NSPoint(x: 6, y: padV + floor((Self.lineH - 10) / 2)), unit: 1, pose: pose, body: Palette.accent, eye: Palette.ink)
        }
        if phase == .waiting { // 三个像素点轮流跳一下
            let jumping = (tick / 2) % 4
            for i in 0..<3 {
                let up = i == jumping
                (up ? Palette.accent : ChatStyle.dim).setFill()
                px(NSRect(x: bubble.minX + padH + CGFloat(i) * 9, y: padV + floor((Self.lineH - 3) / 2) - (up ? 3 : 0), width: 3, height: 3))
            }
        }
    }
}

/// 消息列表（放在滚动视图里）。没有消息时画一只大一点的 Clawd 和一句话。
final class ChatLogView: NSView {
    static let gap: CGFloat = 14
    private(set) var bubbles: [BubbleView] = []

    override var isFlipped: Bool { true }

    @discardableResult
    func add(_ b: BubbleView) -> BubbleView {
        bubbles.append(b)
        addSubview(b)
        needsDisplay = true
        return b
    }

    func remove(_ b: BubbleView) {
        bubbles.removeAll { $0 === b }
        b.removeFromSuperview()
        needsDisplay = true
    }

    func removeAll() {
        bubbles.forEach { $0.removeFromSuperview() }
        bubbles.removeAll()
        needsDisplay = true
    }

    /// 从上到下排好所有消息；自己的高度至少填满可见区域
    func relayout(width: CGFloat, minHeight: CGFloat) {
        var y: CGFloat = 12
        for b in bubbles {
            let h = b.layout(width: width)
            b.frame = NSRect(x: 0, y: y, width: width, height: h)
            y += h + Self.gap
        }
        setFrameSize(NSSize(width: width, height: max(minHeight, y)))
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard bubbles.isEmpty else { return }
        let u: CGFloat = 4
        let o = NSPoint(x: floor(bounds.midX - 9 * u), y: floor(bounds.midY - 5 * u - 16))
        drawClawd(at: o, unit: u, pose: Pose(face: .happy), body: Palette.accent, eye: Palette.ink)
        let s = NSAttributedString(string: "有什么想聊的？", attributes: [.font: ChatStyle.font, .foregroundColor: ChatStyle.dim])
        s.draw(at: NSPoint(x: floor(bounds.midX - s.size().width / 2), y: o.y + 10 * u + 14))
    }
}

// MARK: - 输入框

final class ChatInputTextView: ChatTextView {
    var placeholder = "" { didSet { if placeholder != oldValue { needsDisplay = true } } }
    var onFocus: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocus?(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocus?(false) }
        return ok
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true // 占位文字要跟着出现 / 消失
    }

    // 往输入框里拖文件 / 图片：不当文字插进来，转交给整个窗口当附件收下；拖文字还是照常插入
    weak var dropTarget: NSView?
    private var forwarding = false

    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { super.acceptableDragTypes + ChatAttachment.dragTypes }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        forwarding = dropTarget != nil && ChatAttachment.canAttach(sender.draggingPasteboard, promises: true)
        return forwarding ? (dropTarget?.draggingEntered(sender) ?? []) : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        forwarding ? .copy : super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        if forwarding { forwarding = false; dropTarget?.draggingExited(sender) } else { super.draggingExited(sender) }
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        forwarding ? true : super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        forwarding ? (dropTarget?.performDragOperation(sender) ?? false) : super.performDragOperation(sender)
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        if forwarding { forwarding = false } else { super.concludeDragOperation(sender) }
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !hasMarkedText() else { return }
        NSAttributedString(string: placeholder, attributes: ChatStyle.attrs(ChatStyle.dim)).draw(at: textContainerOrigin)
    }
}

/// 输入框：圆角的浅色凹槽（有焦点时描一圈 Clawd 橙），里面的文字框会自己长高，最多 5 行，再多就在里面滚动
final class ChatInputBox: NSView {
    static let maxLines: CGFloat = 5
    static let insetH: CGFloat = 13, insetV: CGFloat = 8

    let textView = ChatInputTextView(usingTextLayoutManager: false)
    private let scroll = NSScrollView()
    var focused = false { didSet { if focused != oldValue { needsDisplay = true } } }

    init() {
        super.init(frame: .zero)
        textView.setUp(color: Palette.text)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.minSize = .zero
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.documentView = textView
        addSubview(scroll)
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { window?.makeFirstResponder(textView) } // 点到边上也算点输入框

    private var lineH: CGFloat { BubbleView.lineH + ChatStyle.lineSpacing }

    /// 只有一行时的高度
    var singleLineHeight: CGFloat { lineH + Self.insetV * 2 }

    /// 在给定宽度下，装下当前文字需要多高
    func height(forWidth w: CGFloat) -> CGFloat {
        guard let lm = textView.layoutManager, let tc = textView.textContainer else { return singleLineHeight }
        scroll.setFrameSize(NSSize(width: max(20, w - Self.insetH * 2), height: scroll.frame.height))
        lm.ensureLayout(for: tc)
        let used = ceil(lm.usedRect(for: tc).height)
        return min(max(used, lineH), lineH * Self.maxLines) + Self.insetV * 2
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        scroll.frame = bounds.insetBy(dx: Self.insetH, dy: Self.insetV)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let shape = ChatStyle.rounded(bounds.insetBy(dx: 0.5, dy: 0.5), radius: singleLineHeight / 2)
        ChatStyle.fill.setFill()
        shape.fill()
        (focused ? Palette.accent.withAlphaComponent(0.85) : ChatStyle.line).setStroke()
        shape.lineWidth = 1
        shape.stroke()
    }
}

// MARK: - 窗口

/// 玻璃底板：新系统（macOS 26 起）用 Liquid Glass，老系统退回毛玻璃。内容视图铺满在上面。
@MainActor
func makeGlass(around content: NSView) -> NSView {
    if #available(macOS 26.0, *) {
        // 不给玻璃着色：系统只在窗口拿到键盘焦点时才把着色叠上去，一点进来聊天整块玻璃就会变暗变浑
        let glass = NSGlassEffectView(frame: content.frame)
        glass.cornerRadius = ChatStyle.radius
        glass.contentView = content
        // 外面再套一层圆角裁剪：窗口有焦点时，玻璃会在四角的方形区域里透出一点底色
        let clip = NSView(frame: content.frame)
        clip.wantsLayer = true
        clip.layer?.cornerRadius = ChatStyle.radius
        clip.layer?.cornerCurve = .continuous
        clip.layer?.masksToBounds = true
        glass.autoresizingMask = [.width, .height]
        clip.addSubview(glass)
        return clip
    }
    let r = ChatStyle.radius
    let mask = NSImage(size: NSSize(width: r * 2 + 1, height: r * 2 + 1), flipped: false) { rect in
        NSColor.black.setFill()
        NSBezierPath(roundedRect: rect, xRadius: r, yRadius: r).fill()
        return true
    }
    mask.capInsets = NSEdgeInsets(top: r, left: r, bottom: r, right: r)
    mask.resizingMode = .stretch
    let blur = NSVisualEffectView(frame: content.frame)
    blur.material = .hudWindow
    blur.blendingMode = .behindWindow
    blur.state = .active
    blur.maskImage = mask
    content.frame = blur.bounds
    content.autoresizingMask = [.width, .height]
    blur.addSubview(content)
    return blur
}

final class ChatPanel: NSPanel {
    var onEscape: (() -> Void)?
    var onCloseRequest: (() -> Void)?
    /// ⌘V 时先问一声：剪贴板里是文件 / 图片就当附件收下（返回 true），否则照常粘贴文字
    var onPaste: (() -> Bool)?

    override var canBecomeKey: Bool { true } // 要能打字
    override var canBecomeMain: Bool { false }

    /// 这个 App 没有主菜单，⌘X / ⌘C / ⌘V / ⌘A / ⌘Z 要自己转给正在用的文字框
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if super.performKeyEquivalent(with: event) { return true }
        guard event.type == .keyDown else { return false }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if mods == [.command, .shift], key == "z" { firstResponder?.undoManager?.redo(); return true }
        guard mods == .command else { return false }
        switch key {
        case "x": return firstResponder?.tryToPerform(#selector(NSText.cut(_:)), with: nil) ?? false
        case "c": return firstResponder?.tryToPerform(#selector(NSText.copy(_:)), with: nil) ?? false
        case "v":
            if onPaste?() == true { return true }
            return firstResponder?.tryToPerform(#selector(NSText.paste(_:)), with: nil) ?? false
        case "a": return firstResponder?.tryToPerform(#selector(NSText.selectAll(_:)), with: nil) ?? false
        case "z": firstResponder?.undoManager?.undo(); return true
        case "w": onCloseRequest?(); return true
        default: return false
        }
    }

    override func cancelOperation(_ sender: Any?) { onEscape?() }
}

/// 窗口里的全部内容：标题栏、消息列表、输入区、底栏；也负责拖动和缩放
final class ChatRootView: NSView {
    struct Edges: OptionSet {
        let rawValue: Int
        static let left = Edges(rawValue: 1), right = Edges(rawValue: 2), top = Edges(rawValue: 4), bottom = Edges(rawValue: 8)
    }

    private enum Drag { case move, resize(Edges) }

    let clearButton = GlassButton(icon: Icons.clear)
    let closeButton = GlassButton(icon: Icons.quit)
    let sendButton = GlassButton(icon: Icons.send, look: .accent)
    let attachButton = GlassButton(icon: Icons.plus, look: .soft)
    let scroll = NSScrollView()
    let log = ChatLogView()
    let inputBox = ChatInputBox()
    let tray = AttachmentTray()
    var title = "" { didSet { needsDisplay = true } }
    var onFrameChanged: (() -> Void)?
    /// 有文件 / 图片拖进窗口并松手：收下了就返回 true
    var onDrop: ((NSPasteboard) -> Bool)?
    private var dropHot = false { didSet { if dropHot != oldValue { needsDisplay = true } } }

    private var drag: Drag?
    private var startMouse = NSPoint.zero
    private var startFrame = NSRect.zero
    private var lastZone: Edges = []

    override init(frame: NSRect) {
        super.init(frame: frame)
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.verticalScroller = ThinScroller()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = false // 一直留着滚动条的位置，内容多起来时气泡不会突然变窄
        scroll.scrollerStyle = .legacy
        scroll.documentView = log
        clearButton.toolTip = "清空对话"
        closeButton.toolTip = "关闭"
        attachButton.toolTip = "添加图片或文件（也可以直接拖进来，或 ⌘V 粘贴）"
        for v in [scroll, tray, inputBox, attachButton, sendButton, clearButton, closeButton] as [NSView] { addSubview(v) }
        inputBox.textView.dropTarget = self
        registerForDraggedTypes(ChatAttachment.dragTypes)
        relayout()
    }

    // MARK: 拖文件进来

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard ChatAttachment.canAttach(sender.draggingPasteboard, promises: true) else { return [] }
        dropHot = true
        return .copy
    }

    override func draggingExited(_ sender: NSDraggingInfo?) { dropHot = false }
    override func draggingEnded(_ sender: NSDraggingInfo) { dropHot = false }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        dropHot = false
        return onDrop?(sender.draggingPasteboard) ?? false
    }

    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: 排版

    var isAtBottom: Bool { scroll.contentView.bounds.maxY >= log.frame.height - 12 }

    func scrollToBottom() {
        let clip = scroll.contentView
        clip.scroll(to: NSPoint(x: 0, y: max(0, log.frame.height - clip.bounds.height)))
        scroll.reflectScrolledClipView(clip)
    }

    /// 重新摆放所有东西。keepBottom 不传时：原来贴着底就继续贴着底（新消息自动滚到底），否则不动。
    func relayout(keepBottom: Bool? = nil) {
        let w = bounds.width, h = bounds.height, pad = ChatStyle.pad
        let stick = keepBottom ?? isAtBottom

        let side: CGFloat = 26
        closeButton.frame = NSRect(x: w - pad - side + 4, y: (ChatStyle.titleH - side) / 2, width: side, height: side)
        clearButton.frame = closeButton.frame.offsetBy(dx: -side - 2, dy: 0)

        // 最下面一排：＋ | 输入框 | 发送；两个圆按钮和输入框的最后一行对齐
        let sendSide: CGFloat = 32
        let inputX = pad + sendSide + 6
        let inputW = w - inputX - 8 - sendSide - pad
        let inputH = inputBox.height(forWidth: inputW)
        let inputBottom = h - pad
        let buttonY = inputBottom - snapHalf((inputBox.singleLineHeight + sendSide) / 2)
        inputBox.frame = NSRect(x: inputX, y: inputBottom - inputH, width: inputW, height: inputH)
        attachButton.frame = NSRect(x: pad, y: buttonY, width: sendSide, height: sendSide)
        sendButton.frame = NSRect(x: w - pad - sendSide, y: buttonY, width: sendSide, height: sendSide)

        // 输入框上面：等着发出去的附件（没有时不占地方）
        let trayH = tray.layout(width: w - pad * 2)
        tray.frame = NSRect(x: pad, y: inputBox.frame.minY - (trayH > 0 ? trayH + 8 : 0), width: w - pad * 2, height: trayH)
        tray.isHidden = trayH == 0

        let top = ChatStyle.titleH
        scroll.frame = NSRect(x: ChatStyle.edge, y: top, width: w - ChatStyle.edge * 2,
                              height: max(0, tray.frame.minY - 8 - top))
        log.relayout(width: scroll.contentSize.width, minHeight: scroll.contentSize.height)
        if stick { scrollToBottom() }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        relayout()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let w = bounds.width, h = bounds.height, pad = ChatStyle.pad

        // 标题栏：像素小 Clawd + 名字，下面一条细线
        let u: CGFloat = 1.5
        drawClawd(at: NSPoint(x: pad + 2, y: snapHalf((ChatStyle.titleH - 10 * u) / 2)), unit: u, pose: Pose(),
                  body: Palette.accent, eye: Palette.ink)
        let name = NSAttributedString(string: title, attributes: [.font: ChatStyle.titleFont, .foregroundColor: Palette.text])
        name.draw(at: NSPoint(x: pad + 2 + 18 * u + 8, y: ChatStyle.titleH / 2 - name.size().height / 2))
        ChatStyle.line.setFill()
        px(NSRect(x: pad, y: ChatStyle.titleH - 1, width: w - pad * 2, height: 1))

        // 右下角的缩放手柄
        drawPixels(Icons.grip, at: NSPoint(x: w - 17, y: h - 17), unit: 1.5, color: NSColor.white.withAlphaComponent(0.28))

        // 拖着文件悬在窗口上：描一圈 Clawd 橙，表示松手就收下
        if dropHot {
            let ring = ChatStyle.rounded(bounds.insetBy(dx: 2, dy: 2), radius: ChatStyle.radius - 2)
            Palette.accent.withAlphaComponent(0.9).setStroke()
            ring.lineWidth = 2
            ring.stroke()
        }
    }

    // MARK: 拖动与缩放

    /// 鼠标在哪条边 / 哪个角上（只算没被按钮、输入框这些盖住的地方）
    func zone(at p: NSPoint) -> Edges {
        guard let sup = superview, hitTest(convert(p, to: sup)) === self else { return [] }
        let e = ChatStyle.edge, c = ChatStyle.corner, w = bounds.width, h = bounds.height
        var z: Edges = []
        if p.x < e { z.insert(.left) } else if p.x >= w - e { z.insert(.right) }
        if p.y < e { z.insert(.top) } else if p.y >= h - e { z.insert(.bottom) }
        if !z.isDisjoint(with: [.left, .right]) { // 靠近角的地方算作角
            if p.y < c { z.insert(.top) } else if p.y >= h - c { z.insert(.bottom) }
        }
        if !z.isDisjoint(with: [.top, .bottom]) {
            if p.x < c { z.insert(.left) } else if p.x >= w - c { z.insert(.right) }
        }
        if p.x >= w - c, p.y >= h - c { z = [.right, .bottom] } // 右下角的手柄整块都能拖
        return z
    }

    private func cursor(for z: Edges) -> NSCursor {
        if #available(macOS 15.0, *) {
            let pos: NSCursor.FrameResizePosition
            switch z {
            case [.left, .top]: pos = .topLeft
            case [.right, .top]: pos = .topRight
            case [.left, .bottom]: pos = .bottomLeft
            case [.right, .bottom]: pos = .bottomRight
            case [.left]: pos = .left
            case [.right]: pos = .right
            case [.top]: pos = .top
            default: pos = .bottom
            }
            return NSCursor.frameResize(position: pos, directions: .all)
        }
        if z.isDisjoint(with: [.top, .bottom]) { return .resizeLeftRight }
        if z.isDisjoint(with: [.left, .right]) { return .resizeUpDown }
        return .crosshair
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero,
                                       options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }

    override func mouseMoved(with event: NSEvent) {
        guard drag == nil else { return }
        let p = convert(event.locationInWindow, from: nil)
        let z = zone(at: p)
        if !z.isEmpty {
            cursor(for: z).set()
        } else if !lastZone.isEmpty {
            // 刚离开边缘：回到普通箭头（输入框等会自己把光标换成它们要的样子）
            NSCursor.arrow.set()
            window?.invalidateCursorRects(for: inputBox.textView)
        }
        lastZone = z
    }

    override func mouseExited(with event: NSEvent) {
        guard drag == nil, !lastZone.isEmpty else { return }
        lastZone = []
        NSCursor.arrow.set()
    }

    override func mouseDown(with event: NSEvent) {
        beginDrag(at: convert(event.locationInWindow, from: nil), mouse: NSEvent.mouseLocation)
    }

    override func mouseDragged(with event: NSEvent) { drag(to: NSEvent.mouseLocation) }
    override func mouseUp(with event: NSEvent) { endDrag() }

    /// p：按下的位置（本视图坐标）；mouse：按下时鼠标在屏幕上的位置
    func beginDrag(at p: NSPoint, mouse: NSPoint) {
        let z = zone(at: p)
        if !z.isEmpty { drag = .resize(z) } else if p.y < ChatStyle.titleH { drag = .move } else { drag = nil; return }
        startMouse = mouse
        startFrame = window?.frame ?? .zero
    }

    func drag(to mouse: NSPoint) {
        guard let drag, let window else { return }
        let dx = mouse.x - startMouse.x, dy = mouse.y - startMouse.y
        switch drag {
        case .move:
            window.setFrame(ChatController.fitted(startFrame.offsetBy(dx: dx, dy: dy), near: mouse), display: true)
        case .resize(let z):
            let vis = (window.screen ?? NSScreen.main)?.visibleFrame
            let minW = ChatStyle.minSize.width, minH = ChatStyle.minSize.height
            let maxW = max(minW, vis?.width ?? .greatestFiniteMagnitude), maxH = max(minH, vis?.height ?? .greatestFiniteMagnitude)
            var f = startFrame
            if z.contains(.right) { f.size.width = min(max(startFrame.width + dx, minW), maxW) }
            if z.contains(.left) {
                f.size.width = min(max(startFrame.width - dx, minW), maxW)
                f.origin.x = startFrame.maxX - f.width
            }
            if z.contains(.top) { // 屏幕坐标 y 朝上：往上拖是变高，但不能顶进菜单栏
                var hgt = min(max(startFrame.height + dy, minH), maxH)
                if let vis { hgt = max(minH, min(hgt, vis.maxY - startFrame.minY)) }
                f.size.height = hgt
            }
            if z.contains(.bottom) {
                f.size.height = min(max(startFrame.height - dy, minH), maxH)
                f.origin.y = startFrame.maxY - f.height
            }
            // 对齐到整点：窗口落在整像素上，里面的像素画才不会发虚
            window.setFrame(NSRect(x: f.minX.rounded(), y: f.minY.rounded(), width: f.width.rounded(), height: f.height.rounded()),
                            display: true)
        }
    }

    func endDrag() {
        guard drag != nil else { return }
        drag = nil
        onFrameChanged?()
    }
}

// MARK: - 对话框控制器

@MainActor
final class ChatController: NSObject, NSTextViewDelegate {
    /// 整个 App 只有一个对话框
    static let shared = ChatController()

    private let backend: ChatBackend = ClaudeBackend()
    private(set) var panel: ChatPanel?
    private(set) var root: ChatRootView!
    private(set) var history: [ChatMessage] = [] // 发给后端的上下文：user / assistant 交替
    private(set) var busy = false                // 正在等回复 / 正在出字
    private var pending: BubbleView?             // 正在生成的那条回复
    private var errorBubble: BubbleView?
    private var partialBubble: BubbleView?       // 出错前已经收到半截的那条回复
    private(set) var attachments: [ChatAttachment] = [] // 等着随下一条消息发出去的图片 / 文件
    private var noticeGen = 0
    private var reply = ""
    private var gen = 0, fadeGen = 0
    private var inputFocused = false
    private var animTimer: Timer?
    private var animTick = 0

    // MARK: 打开 / 关闭

    /// 打开对话框；已经开着就叫到最前（不会再建一个）
    func show() {
        if panel == nil { build() }
        guard let panel else { return }
        fadeGen += 1
        if panel.isVisible {
            panel.animator().alphaValue = 1 // 正在淡出的话拉回来
        } else {
            panel.setFrame(Self.fitted(panel.frame), display: false)
            panel.alphaValue = 0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.12
                panel.animator().alphaValue = 1
            }
        }
        panel.orderFrontRegardless()
        panel.makeKey()
        panel.makeFirstResponder(root.inputBox.textView)
    }

    func close() {
        guard let panel, panel.isVisible else { return }
        saveFrame()
        root.closeButton.resetHover()
        fadeGen += 1
        let gen = fadeGen
        NSAnimationContext.runAnimationGroup({ $0.duration = 0.1; panel.animator().alphaValue = 0 }) { [weak self] in
            DispatchQueue.main.async { if self?.fadeGen == gen { panel.orderOut(nil) } }
        }
    }

    private func build() {
        let frame = Self.fitted(Prefs.chatFrame ?? defaultFrame())
        let p = ChatPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.level = .floating // 浮在普通窗口上面，但在 Clawd 和它的菜单下面
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = false // 系统阴影的圆角和玻璃的对不上，四角会露出一圈方边；玻璃自己的高光已经够把窗口托起来
        p.appearance = NSAppearance(named: .darkAqua) // 玻璃按深色渲染，配浅色的字
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.becomesKeyOnlyIfNeeded = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.onEscape = { [weak self] in self?.stop() }
        p.onCloseRequest = { [weak self] in self?.close() }
        p.onPaste = { [weak self] in self?.attach(from: .general, promises: false) ?? false }

        let r = ChatRootView(frame: NSRect(origin: .zero, size: frame.size))
        r.title = backend.name
        r.closeButton.onClick = { [weak self] in self?.close() }
        r.clearButton.onClick = { [weak self] in self?.clear() }
        r.sendButton.onClick = { [weak self] in
            guard let self else { return }
            if self.busy { self.stop() } else { self.send() }
        }
        r.onFrameChanged = { [weak self] in self?.saveFrame() }
        r.attachButton.onClick = { [weak self] in self?.pickFiles() }
        r.onDrop = { [weak self] pb in self?.attach(from: pb, promises: true) ?? false }
        r.inputBox.textView.delegate = self
        r.inputBox.textView.onFocus = { [weak self] on in
            self?.inputFocused = on
            self?.updateFocus()
        }
        p.contentView = makeGlass(around: r)
        panel = p
        root = r

        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(keyChanged), name: NSWindow.didBecomeKeyNotification, object: p)
        nc.addObserver(self, selector: #selector(keyChanged), name: NSWindow.didResignKeyNotification, object: p)
        nc.addObserver(self, selector: #selector(screensChanged), name: NSApplication.didChangeScreenParametersNotification, object: nil)
        refresh()
    }

    @objc private func keyChanged() { updateFocus() }

    private func updateFocus() { root.inputBox.focused = inputFocused && panel?.isKeyWindow == true }

    // MARK: 位置和大小

    private func defaultFrame() -> NSRect {
        let vis = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let s = ChatStyle.defaultSize
        return NSRect(x: vis.maxX - s.width - 90, y: vis.midY - s.height / 2, width: s.width, height: s.height)
    }

    /// 把窗口框收进屏幕：不小于最小尺寸、不大于屏幕，标题栏一定够得着；并对齐到整点
    static func fitted(_ f: NSRect, near p: NSPoint? = nil) -> NSRect {
        let probe = p ?? NSPoint(x: f.midX, y: f.maxY - 10)
        let screen = NSScreen.screens.first { $0.frame.contains(probe) }
            ?? NSScreen.screens.first { $0.visibleFrame.intersects(f) } ?? NSScreen.main
        var r = f
        r.size.width = max(r.width, ChatStyle.minSize.width)
        r.size.height = max(r.height, ChatStyle.minSize.height)
        if let vis = screen?.visibleFrame {
            r.size.width = min(r.width, max(vis.width, ChatStyle.minSize.width))
            r.size.height = min(r.height, max(vis.height, ChatStyle.minSize.height))
            r.origin.x = min(max(r.minX, vis.minX - r.width + 80), vis.maxX - 80)
            r.origin.y = min(max(r.minY, vis.minY - r.height + ChatStyle.titleH + 20), vis.maxY - r.height)
        }
        return NSRect(x: r.minX.rounded(), y: r.minY.rounded(), width: r.width.rounded(), height: r.height.rounded())
    }

    private func saveFrame() {
        if let panel { Prefs.chatFrame = panel.frame }
    }

    @objc private func screensChanged() {
        guard let panel else { return }
        panel.setFrame(Self.fitted(panel.frame), display: true)
    }

    // MARK: 对话

    func send() {
        guard !busy, let input = root?.inputBox.textView else { return }
        let text = input.string.trimmingCharacters(in: .whitespacesAndNewlines)
        let files = attachments
        guard !text.isEmpty || !files.isEmpty else { return } // 只发附件、不写字也可以
        input.string = ""
        input.needsDisplay = true
        attachments = []
        root.tray.show([], onRemove: { _ in })
        setNotice("")
        dropError()
        if history.last?.role == .user { // 上一条没得到回复（出错后没点重试）：并成一条再发，保持交替
            var last = history[history.count - 1]
            if !text.isEmpty { last.text += (last.text.isEmpty ? "" : "\n\n") + text }
            last.attachments += files
            history[history.count - 1] = last
        } else {
            history.append(ChatMessage(role: .user, text: text, attachments: files))
        }
        root.log.add(BubbleView(kind: .user, text: text, attachments: files))
        request()
    }

    // MARK: 附件

    /// 把文件加到待发的附件里；读不了的在输入框上方说明原因
    func attach(urls: [URL]) {
        var problem = ""
        for url in urls {
            if attachments.count >= ChatAttachment.maxCount {
                problem = "一条消息最多带 \(ChatAttachment.maxCount) 个附件"
                break
            }
            do {
                attachments.append(try ChatAttachment.load(url))
            } catch {
                problem = (error as? AttachmentError)?.message ?? "「\(url.lastPathComponent)」读不出来"
            }
        }
        attachmentsChanged(notice: problem)
    }

    /// 剪贴板（⌘V）或拖进来的东西里有文件 / 图片就收下，返回 true；没有就返回 false，让文字照常粘贴。
    /// promises：是否接受“稍后给文件”的承诺（只有拖放时才有，比如从「照片」里拖出来）
    @discardableResult
    func attach(from pb: NSPasteboard, promises: Bool) -> Bool {
        let urls = ChatAttachment.fileURLs(in: pb)
        if !urls.isEmpty {
            attach(urls: urls)
            return true
        }
        if promises, let receivers = pb.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver],
           !receivers.isEmpty {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ClawdSnip-drops", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            for receiver in receivers {
                receiver.receivePromisedFiles(atDestination: dir, options: [:], operationQueue: .main) { url, error in
                    MainActor.assumeIsolated {
                        if error == nil { ChatController.shared.attach(urls: [url]) }
                        try? FileManager.default.removeItem(at: url) // 内容已经读进内存，临时文件不留
                    }
                }
            }
            return true
        }
        guard let data = ChatAttachment.imageData(in: pb) else { return false }
        if attachments.count >= ChatAttachment.maxCount {
            attachmentsChanged(notice: "一条消息最多带 \(ChatAttachment.maxCount) 个附件")
        } else if let image = ChatAttachment.image(data, name: "粘贴的图片") {
            attachments.append(image)
            attachmentsChanged(notice: "")
        } else {
            attachmentsChanged(notice: "这张图片读不出来")
        }
        return true
    }

    func removeAttachment(at index: Int) {
        guard attachments.indices.contains(index) else { return }
        attachments.remove(at: index)
        attachmentsChanged(notice: "")
    }

    /// 点「＋」：弹出系统的文件选择窗口
    func pickFiles() {
        let open = NSOpenPanel()
        open.message = "选择要发给 \(backend.name) 的图片或文件"
        open.prompt = "添加"
        open.allowsMultipleSelection = true
        open.canChooseFiles = true
        open.canChooseDirectories = false
        open.level = .modalPanel // 对话框是悬浮窗口，选择窗口要比它更靠前
        NSApp.activate(ignoringOtherApps: true) // 这个 App 平时不抢焦点；要在选择窗口里打字、搜索，得先站到前台
        open.begin { [weak self] response in
            MainActor.assumeIsolated {
                guard let self else { return }
                if response == .OK { self.attach(urls: open.urls) }
                self.panel?.makeKey()
                self.panel?.makeFirstResponder(self.root.inputBox.textView)
            }
        }
    }

    private func attachmentsChanged(notice: String) {
        guard let root else { return }
        root.tray.show(attachments, onRemove: { [weak self] i in self?.removeAttachment(at: i) })
        setNotice(notice)
        refresh()
        root.relayout()
        panel?.makeFirstResponder(root.inputBox.textView) // 加完附件接着就能打字
    }

    /// 输入框上方的一句提示；过几秒自己收起
    private func setNotice(_ text: String) {
        guard let root else { return }
        noticeGen += 1
        if root.tray.notice != text {
            root.tray.notice = text
            root.relayout()
        }
        if !text.isEmpty {
            let g = noticeGen
            DispatchQueue.main.asyncAfter(deadline: .now() + 6) { [weak self] in
                if self?.noticeGen == g { self?.setNotice("") }
            }
        }
    }

    private func request() {
        busy = true
        reply = ""
        gen += 1
        let g = gen
        pending = root.log.add(BubbleView(kind: .assistant, phase: .waiting))
        startAnim()
        refresh()
        root.relayout(keepBottom: true)
        backend.send(history, onDelta: { [weak self] piece in
            guard let self, self.gen == g else { return }
            self.reply += piece
            self.pending?.phase = .streaming
            self.pending?.append(piece)
            self.root.relayout()
        }, onFinish: { [weak self] failure in
            guard let self, self.gen == g else { return }
            self.finish(failure)
        })
    }

    private func finish(_ failure: ChatFailure?) {
        busy = false
        stopAnim()
        let got = !reply.isEmpty
        if got {
            pending?.phase = .done
            history.append(ChatMessage(role: .assistant, text: reply))
        } else if let pending {
            root.log.remove(pending)
        }
        if let failure = failure ?? (got ? nil : ChatFailure(message: "没有收到回复内容")) {
            // 出错：在列表里说清楚，给一个「重试」；能补救的（比如没登录）再给一个补救按钮
            let e = BubbleView(kind: .error, text: failure.message)
            var actions: [(label: String, run: () -> Void)] = []
            if let fix = failure.fix { actions.append(fix) }
            actions.append((label: "重试", run: { [weak self] in self?.retry() }))
            e.actions = actions
            errorBubble = root.log.add(e)
            partialBubble = got ? pending : nil
        }
        pending = nil
        refresh()
        root.relayout()
    }

    /// 重试上一条：报错收掉，出错前收到的半截回复也丢掉，重新请求
    func retry() {
        guard !busy, errorBubble != nil else { return }
        if let partialBubble, history.last?.role == .assistant {
            history.removeLast()
            root.log.remove(partialBubble)
        }
        dropError()
        guard history.last?.role == .user else { refresh(); root.relayout(); return }
        request()
    }

    private func dropError() {
        if let errorBubble { root.log.remove(errorBubble) }
        errorBubble = nil
        partialBubble = nil
    }

    /// 停止回复；已经出来的字留着
    func stop() {
        guard busy else { return }
        backend.cancel()
        gen += 1
        busy = false
        stopAnim()
        if reply.isEmpty {
            reply = "（已停止）"
            pending?.append(reply)
        }
        pending?.phase = .done
        history.append(ChatMessage(role: .assistant, text: reply))
        pending = nil
        refresh()
        root.relayout()
    }

    /// 清空对话：上下文一起清掉，正在回复的也停下
    func clear() {
        backend.reset()
        gen += 1
        busy = false
        stopAnim()
        history.removeAll()
        reply = ""
        pending = nil
        errorBubble = nil
        partialBubble = nil
        root.log.removeAll()
        refresh()
        root.relayout(keepBottom: true)
        panel?.makeFirstResponder(root.inputBox.textView)
    }

    private func refresh() {
        guard let root else { return }
        let empty = root.inputBox.textView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        root.sendButton.icon = busy ? Icons.stop : Icons.send
        root.sendButton.isEnabled = busy || !empty || !attachments.isEmpty
        root.clearButton.isEnabled = busy || !root.log.bubbles.isEmpty
        root.inputBox.textView.placeholder = busy ? "正在回复 · 按 Esc 停止" : "给 \(backend.name) 发消息"
    }

    // MARK: 动画（只在等回复 / 出字时运行）

    private func startAnim() {
        guard animTimer == nil else { return }
        let t = Timer(timeInterval: 1 / tickHz, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.animTick += 1
                self.pending?.tick = self.animTick
            }
        }
        t.tolerance = 0.02
        RunLoop.main.add(t, forMode: .common)
        animTimer = t
    }

    private func stopAnim() {
        animTimer?.invalidate()
        animTimer = nil
    }

    // MARK: 输入框

    func textDidChange(_ notification: Notification) {
        refresh()
        root.relayout() // 输入框会跟着行数长高
    }

    func textView(_ textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.insertNewline(_:)) { // 输入法选词时的回车不会走到这里
            if NSApp.currentEvent?.modifierFlags.contains(.shift) == true {
                textView.insertNewlineIgnoringFieldEditor(nil) // Shift+Enter：换行
            } else {
                send()
            }
            return true
        }
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            stop()
            return true
        }
        return false
    }
}
