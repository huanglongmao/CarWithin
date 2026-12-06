// Adapted from xmz28/ninebot_pro: NinebotPro/Networking/TailingConnection.swift
import Foundation

struct TailingPhoneInfo {
    let package: String
    let versionCode: Int
    let model: String
    let systemVersion: String
    let width: Int
    let height: Int
    let rotation: Int

    func display(mode: Int) -> [String: Any] {
        ["displayRotation": mode == 2 ? 0 : rotation,
         "width": mode == 2 ? min(width, height) : width,
         "height": mode == 2 ? max(width, height) : height,
         "enableAccessibility": false, "enableAOAHid": false, "mode": mode]
    }
}

struct TailingPorts {
    let control: UInt16
    let auxiliary: UInt16
    let video: UInt16
    let announcement: UInt16
    static let ios = TailingPorts(control: 10922, auxiliary: 10711, video: 10710, announcement: 10930)
}

/// Single contact sent by the WHM (Wuyang-Honda) dashboard on the PXC media-control connection.
struct WHMTouchInput {
    enum Update: Equatable { case contact(CGPoint), release }
    private(set) var active = false

    mutating func read(_ data: Data, canvas: InstrumentFrameSize, source: InstrumentFrameSize) -> Update? {
        guard data.count == 18, data.uint16LE(6) == 0 else { return nil }
        let action = data.uint16LE(0)
        if action == 1 {
            guard active else { return nil }
            active = false
            return .release
        }
        guard action == 2 || (action == 3 && active),
              source.width > 1, source.height > 1 else { return nil }
        let rect = canvas.fittedRect(for: CGSize(width: source.width, height: source.height))
        let pixel = CGPoint(x: Int(data.uint16LE(2)), y: Int(data.uint16LE(4)))
        guard rect.width > 1, rect.height > 1, action != 2 || rect.contains(pixel) else { return nil }
        active = true
        return .contact(CGPoint(x: min(1, max(0, (pixel.x - rect.minX) / (rect.width - 1))),
                                y: min(1, max(0, (pixel.y - rect.minY) / (rect.height - 1)))))
    }
}

/// 台铃、极核和 WHM 共用的 iOS PXC 投屏会话。
final class TailingConnection: @unchecked Sendable {
    private let localIP: String
    private let expectedPeer: WHMDashboardPeer?
    private var peerPort: UInt16
    private var verifiedPeer: WHMDashboardPeer?
    var connectedWHMPeer: WHMDashboardPeer? {
        condition.lock(); defer { condition.unlock() }
        return verifiedPeer
    }
    private var targetIP: String
    private let profile: TailingDisplayProfile
    private let phone: TailingPhoneInfo
    private let ports: TailingPorts
    private let identityProvider: () throws -> TailingIdentity
    private let log: (String) -> Void
    private let condition = NSCondition()
    private var resources: [TailingSocket] = []
    private var timers: [DispatchSourceTimer] = []
    private var closed = false
    private var closeComplete = false
    private var failure: Error?
    private var identity: TailingIdentity?
    private var huid: String?
    private var signedHUID: Data?
    private var video: TailingSocket?
    private var reverseControl: TailingSocket?
    private let onNavigation: TailingNavigation.Handler?
    private let navigationQueue = DispatchQueue(label: "CarWithin.whm.navigation-replies")
    private var navigationIdentifier: UInt32 = 0x10000
    private var sentH264Prefix = false
    private var mediaStarted = false
    private var mediaSize: InstrumentFrameSize?
    private let touchSourceSize: InstrumentFrameSize
    private let onTouch: ((WHMTouchInput.Update) -> Void)?
    private var touchInput = WHMTouchInput()
    private var isZeeho: Bool { profile.isZeeho }
    private var dashboard: String { profile.dashboardName }

    init(localIP: String, targetIP: String, profile: TailingDisplayProfile, phone: TailingPhoneInfo,
         ports: TailingPorts = .ios, identityProvider: @escaping () throws -> TailingIdentity = TailingIdentity.load,
         sourceSize: InstrumentFrameSize? = nil, onTouch: ((WHMTouchInput.Update) -> Void)? = nil,
         expectedPeer: WHMDashboardPeer? = nil, onNavigation: TailingNavigation.Handler? = nil,
         log: @escaping (String) -> Void) {
        self.localIP = localIP; self.targetIP = expectedPeer?.address ?? targetIP; self.profile = profile; self.phone = phone
        self.expectedPeer = expectedPeer
        self.peerPort = expectedPeer?.port ?? ports.announcement
        self.ports = ports; self.identityProvider = identityProvider; self.log = log
        self.touchSourceSize = sourceSize ?? profile.preferredSize
        self.onTouch = onTouch
        self.onNavigation = onNavigation
    }

    @discardableResult
    func start() throws -> InstrumentFrameSize {
        let loaded = try identityProvider()
        condition.lock(); identity = loaded; condition.unlock()
        var discoveredSocket: TailingSocket?
        if profile.isWHM && targetIP.isEmpty {
            if let endpoint = EasyConnDiscovery.find(expected: nil, requiresPackage: false) {
                targetIP = endpoint.address
                peerPort = endpoint.port
                log("\(dashboard) EasyConn mDNS: \(targetIP):\(peerPort)")
            } else if let address = TailingDiscovery.whmHotspotAddress(for: localIP) {
                targetIP = address
                log("\(dashboard) 未发现 EasyConn 服务，尝试仪表热点地址 \(targetIP):\(peerPort)")
            } else {
                throw TailingError.protocolFailure(CWL("未发现 {1}，请检查仪表苹果热点或填写仪表 IP", [dashboard]))
            }
        } else if targetIP.isEmpty && isZeeho {
            log("极核正在自动查找仪表 IP，本机 Wi-Fi 地址 \(localIP)")
            let discovered = try TailingDiscovery.connect(localIP: localIP, port: ports.announcement,
                track: { [self] in try tracked($0) }, check: { [self] in try checkHealth() })
            targetIP = discovered.address
            discoveredSocket = discovered.socket
            log("极核发现仪表候选地址 \(targetIP)，正在验证 PXC 投屏请求")
        }
        try checkHealth()
        // 先全部监听，再请求仪表反向连接；不使用所有网卡的通配地址。
        var listeners: [(UInt16, TailingSocket)] = []
        for port in [ports.control, ports.auxiliary, ports.video] {
            let server = try tracked(TailingSocket.create())
            try server.listen(localIP: localIP, port: port)
            listeners.append((port, server))
        }
        for (port, server) in listeners {
            DispatchQueue.global(qos: .userInitiated).async { [self] in accept(server, port: port) }
        }
        log("\(dashboard) TCP 已监听 \(localIP):\(ports.control)/\(ports.auxiliary)/\(ports.video)，正在协商")
        let announcement: TailingSocket
        if let discoveredSocket { announcement = discoveredSocket }
        else {
            announcement = try tracked(TailingSocket.create())
            try announcement.connect(localIP: localIP, remoteIP: targetIP, port: peerPort)
        }
        defer { announcement.close() }
        try announcement.write(TailingProtocol.control(0x70000010, payload: TailingProtocol.json([
            "phoneType": "iOS", "packageName": phone.package
        ])))
        let reply = try TailingProtocol.readControl { try announcement.readExactly($0, timeout: 3) }
        guard reply.command == 0x70000011,
              try TailingProtocol.object(reply.payload)["status"] as? Bool == true else {
            throw TailingError.protocolFailure(CWL("仪表未接受 iOS 投屏请求"))
        }
        let deadline = Date().addingTimeInterval(20)
        condition.lock()
        defer { condition.unlock() }
        while !closed && failure == nil && (signedHUID == nil || video == nil || !mediaStarted || (profile.usesH264 && reverseControl == nil)) {
            if !condition.wait(until: deadline) { throw TailingError.timeout(CWL("媒体会话未就绪，请退出官方投屏并重新开启仪表投屏")) }
        }
        try checkLocked()
        guard let mediaSize else { throw TailingError.protocolFailure("仪表启动了视频但未协商画面尺寸") }
        if isZeeho {
            UserDefaults.standard.set(targetIP, forKey: TailingDiscovery.savedAddressKey)
            log("极核仪表连接地址 \(targetIP)，PXC 握手及媒体协商通过")
        }
        log("\(dashboard) 媒体协商完成，等待仪表逐帧请求")
        return mediaSize
    }

    @discardableResult
    func sendJPEG(_ jpeg: Data) throws -> (pullWait: TimeInterval, writeTime: TimeInterval) {
        let (socket, pullWait) = try readFrameRequest()
        let packet = try TailingProtocol.jpeg(jpeg)
        let writeStarted = ProcessInfo.processInfo.systemUptime
        do {
            try socket.write(packet)
        } catch {
            throw terminalError(or: TailingError.channel(CWL("发送 JPEG"), error))
        }
        return (pullWait, ProcessInfo.processInfo.systemUptime - writeStarted)
    }

    func waitForH264Request() throws {
        _ = try readFrameRequest()
    }

    // 视频请求与发送由同一个会话任务顺序执行。
    func sendH264(_ accessUnit: Data) throws {
        let socket = try videoSocket()
        let packet = try TailingProtocol.h264(accessUnit, includePrefix: !sentH264Prefix)
        do {
            try socket.write(packet)
            sentH264Prefix = true
        } catch {
            throw terminalError(or: TailingError.channel(CWL("发送 H.264"), error))
        }
    }

    private func videoSocket() throws -> TailingSocket {
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
        guard let video else { throw TailingError.closed }
        return video
    }

    private func readFrameRequest() throws -> (TailingSocket, TimeInterval) {
        let socket = try videoSocket()
        let pullStarted = ProcessInfo.processInfo.systemUptime
        let request: TailingProtocol.Auxiliary
        do {
            request = try TailingProtocol.readAuxiliary { try socket.readExactly($0, timeout: 5) }
        } catch {
            throw terminalError(or: TailingError.channel(CWL("等待视频拉帧请求"), error))
        }
        let pullWait = ProcessInfo.processInfo.systemUptime - pullStarted
        guard request.command == 0x72, request.payload.isEmpty else {
            throw TailingError.protocolFailure(String(format: CWL("视频通道收到 0x%04x（%d 字节），预期空载荷 0x72"),
                                                     Int(request.command), request.payload.count))
        }
        return (socket, pullWait)
    }

    func checkHealth() throws {
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
    }

    private func terminalError(or fallback: Error) -> Error {
        do { try checkHealth() } catch { return error }
        return fallback
    }

    func close() {
        condition.lock()
        if closed {
            while !closeComplete { condition.wait() }
            condition.unlock()
            return
        }
        closed = true
        if touchInput.active { onTouch?(.release) }
        let sockets = resources
        let pendingTimers = timers
        let reverse = failure == nil ? reverseControl : nil
        resources.removeAll(); timers.removeAll()
        condition.broadcast()
        condition.unlock()
        pendingTimers.forEach { $0.cancel() }
        if let reverse {
            do {
                try sendMirrorControl(reverse, start: false, identifier: UInt32.max, timeout: 0.25)
                log(CWL("{1} 已发送停止投屏通知", [dashboard]))
            } catch {
                log(CWL("{1} 停止通知发送失败：{2}", [dashboard, error.localizedDescription]))
            }
        }
        sockets.forEach { $0.close() }
        condition.lock()
        closeComplete = true
        condition.broadcast()
        condition.unlock()
    }

    private func tracked(_ socket: TailingSocket) throws -> TailingSocket {
        condition.lock()
        defer { condition.unlock() }
        if closed { socket.close(); throw TailingError.closed }
        resources.append(socket)
        return socket
    }

    /// 输入诊断：按字节打印仪表发来的输入帧，用来确认按键/触摸的真实格式。
    private func logInput(_ name: String, _ payload: Data) {
        let head = payload.prefix(48).map { String(format: "%02x", $0) }.joined(separator: " ")
        log("[输入诊断] \(name) \(payload.count) 字节: \(head)\(payload.count > 48 ? " …" : "")")
    }

    private func accept(_ server: TailingSocket, port: UInt16) {
        do {
            while true {
                let socket = try tracked(server.accept(remoteIP: targetIP))
                if isZeeho { log(CWL("极核 TCP{1} 已回连", [String(describing: port)])) }
                if profile.isWHM { log("\(dashboard) TCP\(port) 已回连") }
                if port == ports.video {
                    condition.lock()
                    if video == nil && !closed { video = socket; condition.broadcast() }
                    else { socket.close() }
                    condition.unlock()
                } else {
                    DispatchQueue.global(qos: .userInitiated).async { [self] in
                        do {
                            if port == ports.auxiliary { try auxiliary(socket) }
                            else { try control(socket) }
                        } catch {
                            let channel = port == ports.auxiliary ? CWL("媒体控制 TCP{1}", [String(describing: port)]) : CWL("会话控制 TCP{1}", [String(describing: port)])
                            fail(TailingError.channel(channel, error))
                        }
                    }
                }
            }
        } catch { fail(error) }
    }

    private func control(_ socket: TailingSocket) throws {
        var reverseStarted = false
        var reportedUnsupported = false
        while true {
            // 连接在两条完整消息之间可以静默，收到半条消息后仍限制读取时间。
            var readingHeader = true
            let request = try TailingProtocol.readControl { count in
                defer { readingHeader = false }
                return try socket.readExactly(count, waitForFirstByte: readingHeader)
            }
            var payload = Data()
            switch request.command {
            case 0x10000, 0x20000, 0x10740, 0x10040, 0x70000000:
                break
            case 0x10690 where isZeeho || profile.isWHM, 0x10780 where isZeeho:
                // 两种仪表的链路速率通知都要回执；运行日志通知沿用极核配置。
                break
            case TailingNavigation.requestCommand where profile.isWHM:
                try replyControl(socket, request, payload: Data())
                log("\(dashboard) Bulk 已回执 0x10341")
                receiveNavigation(request.payload)
                continue
            case TailingNavigation.resultReceiptCommand where profile.isWHM:
                continue
            case 0x10630 where profile.isWHM:
                // Weather delivery is a separate command. This reply acknowledges the query.
                try replyControl(socket, request, payload: Data())
                log("\(dashboard) 已确认天气查询 0x10630 → 0x10631")
                continue
            case 0x10430 where profile.isWHM:
                // The SDK checks both coordinate types before it reads the validity flag.
                payload = try TailingProtocol.json(["status": false, "longitude": 0.0, "latitude": 0.0])
                try replyControl(socket, request, payload: payload)
                log("\(dashboard) 已回应 GPS 查询 0x10430 → 0x10431，当前无定位")
                continue
            case 0x104a0 where profile == .whm(.nwt150):
                // sendOTAFtpServiceRequest waits for the receipt before it returns.
                try replyControl(socket, request, payload: Data())
                log("\(dashboard) 已确认 OTA 服务请求 0x104a0 → 0x104a1")
                continue
            case 0x103b0 where profile.isWHM:
                try replyControl(socket, request, payload: Data())
                log("\(dashboard) 收到 0x103b0，已回复 0x103b1 接收确认")
                continue
            case 0x10200 where profile.isWHM:
                try replyControl(socket, request, payload: Data())
                log("\(dashboard) 收到仪表夜间模式通知，已回复 0x10201")
                continue
            case 0x103e0 where isZeeho || profile.isWHM:
                // 0x103e1 是收件确认。序列号校验结果使用独立命令。
                try replyControl(socket, request, payload: Data())
                log("\(dashboard) 收到 0x103e0，已回复 0x103e1 接收确认")
                continue
            case 0x10010:
                let object = try TailingProtocol.object(request.payload)
                guard let name = object["HUName"] as? String, !name.isEmpty, name.utf8.count <= 128,
                      let huid = object["HUID"] as? String, !huid.isEmpty else {
                    throw TailingError.protocolFailure(CWL("仪表设备资料不完整"))
                }
                if let expectedPeer, name != expectedPeer.name {
                    throw TailingError.protocolFailure(CWL("仪表名称与断线前不符，取消本次重连"))
                }
                if profile.usesH264 && name == "TL-DASH-V2" {
                    throw TailingError.protocolFailure(CWL("目标报告台铃 TL-DASH-V2，请检查仪表配置"))
                }
                if profile == .tailing43 && name != "TL-DASH-V2" {
                    throw TailingError.protocolFailure(CWL("目标能力不是已支持的 TL-DASH-V2"))
                }
                condition.lock(); let identity = self.identity; condition.unlock()
                guard let identity else { throw TailingError.closed }
                let signature = try identity.sign(huid)
                payload = try TailingProtocol.json([
                    "pxcVersion": "1.0.2", "phoneUUID": identity.phoneID,
                    "phoneBrand": "iPhone", "phoneModel": phone.model,
                    "phoneOsVersion": phone.systemVersion, "phoneOs": "iOS",
                    "package": phone.package, "versionCode": phone.versionCode, "token": 0,
                    "pubkey": try identity.publicKey().base64EncodedString(),
                    "encryptedHUID": signature.base64EncodedString(), "bluetoothName": "",
                    "supportH264IFrame": profile.usesH264, "supportFunction": 128, "mirrorRequestReconnect": true
                ])
                try replyControl(socket, request, payload: payload)
                condition.lock()
                if profile.isWHM {
                    verifiedPeer = WHMDashboardPeer(address: targetIP, port: peerPort, name: name)
                }
                self.huid = huid; signedHUID = signature; condition.broadcast()
                condition.unlock()
                log(CWL("仪表报告 HUName={1}，已回应本机 RSA2048 身份", [String(describing: name.debugDescription)]))
                continue
            case 0x10450:
                let time = Int64(Date().timeIntervalSince1970 * 1_000)
                payload = try TailingProtocol.json([
                    "time": time, "currentTime": time + Int64(TimeZone.current.secondsFromGMT()) * 1_000,
                    "currentTimeZone": TimeZone.current.identifier
                ])
            case 0x80000010:
                // 与安卓修正一致：这是“不支持”回应，不是请求。可选状态不被支持时，
                // 仍等待身份、媒体配置与启动三个必要条件，不触发额外状态发送。
                if !reportedUnsupported {
                    reportedUnsupported = true
                    log(CWL("仪表报告不支持某项控制消息，继续核对必要媒体协商"))
                }
                continue
            case 0x20021, 0x20031, 0x204c1, 0x20491, 0x20051, 0x20591, 0x205a1, 0x70000001:
                continue // 回应不再回应，避免往返循环。
            default:
                if let acknowledgement = try TailingProtocol.zeehoExtensionReply(to: request, profile: profile) {
                    try socket.write(acknowledgement)
                    log(String(format: "极核扩展通知 0x%08x（%d 字节），已回复 0x%08x 接收确认",
                               request.command, request.payload.count, request.command + 1))
                    continue
                }
                // 车上按键可能从这条通道下来。先记录原始帧，不认识的命令只记日志、不中断会话，
                // 方便确认真实字段格式（诊断用，不改变既有行为）。
                logInput(String(format: "会话控制 0x%08x", request.command), request.payload)
                continue
            }
            try replyControl(socket, request, payload: payload)
            if request.command == 0x20000 && !reverseStarted {
                reverseStarted = true
                try sendControl(socket, command: 0x204c0, identifier: 1, object: ["state": 0, "msg": ""])
                try sendControl(socket, command: 0x20020, identifier: 2, object: phone.display(mode: 2))
                try sendControl(socket, command: 0x20030, identifier: 3, object: phone.display(mode: 1))
                try socket.write(TailingProtocol.control(0x20050, identifier: 4))
                try sendControl(socket, command: 0x205a0, identifier: 5, object: ["isMaskVisible": false])
                if profile.usesH264 { try startH264Mirror(socket) }
                startHeartbeat(socket)
            }
        }
    }

    private func receiveNavigation(_ payload: Data) {
        guard let onNavigation, let request = TailingNavigation.Request.read(payload) else { return }
        let deadline = ProcessInfo.processInfo.systemUptime + 2.7
        let valid: () -> Bool = { [weak self] in
            guard let self, ProcessInfo.processInfo.systemUptime < deadline else { return false }
            self.condition.lock()
            defer { self.condition.unlock() }
            return !self.closed && self.failure == nil && self.signedHUID != nil &&
                self.mediaStarted && self.reverseControl != nil
        }
        guard valid() else { return }
        onNavigation(request, valid) { [weak self] reply in
            self?.navigationQueue.async { [weak self] in
                guard let self, valid() else { return }
                self.condition.lock()
                let reverse = self.reverseControl
                self.condition.unlock()
                guard let reverse else { return }
                self.navigationIdentifier &+= 1
                do {
                    let json = try JSONEncoder().encode(reply)
                    let message = try TailingProtocol.control(TailingNavigation.resultCommand,
                        identifier: self.navigationIdentifier, payload: json)
                    try reverse.write(message, timeout: 0.25)
                    self.log("\(self.dashboard) Bulk 导航已应答 \(reply.result.rawValue)，后续 \(reply.next.rawValue)，候选 \(reply.count)")
                } catch {
                    self.log("\(self.dashboard) Bulk 导航应答发送失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func replyControl(_ socket: TailingSocket, _ request: TailingProtocol.Control, payload: Data) throws {
        try socket.write(TailingProtocol.control(request.command &+ 1, identifier: request.identifier, payload: payload))
    }

    private func sendControl(_ socket: TailingSocket, command: UInt32, identifier: UInt32,
                             object: [String: Any]) throws {
        try socket.write(TailingProtocol.control(command, identifier: identifier, payload: TailingProtocol.json(object)))
    }

    private func startH264Mirror(_ socket: TailingSocket) throws {
        condition.lock()
        defer { condition.unlock() }
        try checkLocked()
        guard reverseControl == nil else { return }
        try sendMirrorControl(socket, start: true, identifier: 6, timeout: 0.25)
        reverseControl = socket
        log(CWL("{1} 已发送开始投屏通知", [dashboard]))
        condition.broadcast()
    }

    private func sendMirrorControl(_ socket: TailingSocket, start: Bool, identifier: UInt32,
                                   timeout: TimeInterval) throws {
        let payload = try TailingProtocol.json(["control": start ? 1 : 0])
        try socket.write(TailingProtocol.control(0x20590, identifier: identifier, payload: payload), timeout: timeout)
    }

    private func startHeartbeat(_ socket: TailingSocket) {
        // iOS 成功抓包中同屏状态只在启动时发送，反向连接随后用 0x70000000 保活。
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "com.hanlin.ninebotpro.tailing.status"))
        var identifier: UInt32 = profile.usesH264 ? 7 : 6
        timer.schedule(deadline: .now() + 2, repeating: 2)
        timer.setEventHandler { [weak self, weak socket] in
            guard let self, let socket else { return }
            do {
                try socket.write(TailingProtocol.control(0x70000000, identifier: identifier))
                identifier &+= 1
            } catch { self.fail(TailingError.channel(CWL("发送会话保活"), error)) }
        }
        condition.lock()
        let stopped = closed
        if !stopped { timers.append(timer) }
        // 即便已经停止，也先激活再取消，避免释放未激活的 dispatch source。
        timer.resume()
        if stopped { timer.cancel() }
        condition.unlock()
    }

    private func auxiliary(_ socket: TailingSocket) throws {
        var firstMessage = true
        var loggedTouch = false
        while true {
            // 此通道可能长时间空闲，停止通过 shutdown 唤醒。
            var readingHeader = true
            let request = try TailingProtocol.readAuxiliary { count in
                defer { readingHeader = false }
                return try socket.readExactly(count, waitForFirstByte: readingHeader)
            }
            if firstMessage && profile.isWHM {
                log(String(format: "\(dashboard) 媒体控制首条完整消息 0x%04x（%d 字节）",
                           Int(request.command), request.payload.count))
                firstMessage = false
            }
            var payload = Data()
            let response: UInt16
            switch request.command {
            case 0x10:
                guard request.payload.count >= 32 else {
                    throw TailingError.protocolFailure(CWL("媒体配置载荷不足 32 字节"))
                }
                let reported = InstrumentFrameSize(width: Int(request.payload.uint16LE(0)),
                                                   height: Int(request.payload.uint16LE(2)))
                guard let size = profile.outputSize(for: reported) else {
                    throw TailingError.protocolFailure("仪表媒体尺寸 \(reported) 与 \(dashboard) 配置不符")
                }
                let deadline = Date().addingTimeInterval(5)
                condition.lock()
                while signedHUID == nil && !closed {
                    if !condition.wait(until: deadline) { break }
                }
                let signature = signedHUID, huid = self.huid, identity = self.identity
                condition.unlock()
                guard let signature, let huid, let identity,
                      let echoed = Data(base64Encoded: request.payload.dropFirst(32), options: .ignoreUnknownCharacters),
                      echoed == signature else { throw TailingError.protocolFailure(CWL("媒体身份回显不匹配")) }
                try identity.verify(echoed, huid: huid)
                condition.lock()
                if mediaStarted, mediaSize != size {
                    condition.unlock()
                    throw TailingError.protocolFailure("仪表已改为 \(size)，请重新连接以切换编码尺寸")
                }
                mediaSize = size
                condition.unlock()
                payload = TailingProtocol.mediaConfiguration(size: size, h264: profile.usesH264)
                response = 0x11
                log("媒体身份回显校验通过，仪表报告 \(reported)，回应 \(profile.usesH264 ? "H.264" : "JPEG") / \(size)")
            case 0x70:
                condition.lock(); let ready = mediaSize != nil; condition.unlock()
                guard ready else { throw TailingError.protocolFailure(CWL("仪表在配置完成前请求媒体启动")) }
                try socket.write(TailingProtocol.auxiliary(0x71, token: request.token))
                condition.lock(); mediaStarted = true; condition.broadcast(); condition.unlock()
                continue
            case 0x40: response = 0x41
            case 0x30:
                response = 0x31; payload.appendLE(UInt32(5002)); payload.appendLE(UInt32(1))
            case 0x60:
                response = 0x61; payload = try TailingProtocol.json(["supportFunction": 0])
            case 0x20:
                if profile.isWHM {
                    var firstContact = false
                    condition.lock()
                    if !closed, mediaStarted, let mediaSize,
                       let update = touchInput.read(request.payload, canvas: mediaSize, source: touchSourceSize) {
                        onTouch?(update)
                        firstContact = !loggedTouch && touchInput.active && onTouch != nil
                    }
                    condition.unlock()
                    if firstContact {
                        loggedTouch = true
                        log("\(dashboard) 已向 CarPlay 转发首次触摸")
                    }
                    continue
                }
                logInput("反控触摸 0x20", request.payload)
                continue
            default:
                response = 0x7f02
                logInput(String(format: "媒体控制 0x%04x", request.command), request.payload)
            }
            try socket.write(TailingProtocol.auxiliary(response, token: request.token, payload: payload))
        }
    }

    private func checkLocked() throws {
        if let failure { throw failure }
        if closed { throw TailingError.closed }
    }

    private func fail(_ error: Error) {
        condition.lock()
        let shouldFail = !closed && failure == nil
        if shouldFail { failure = error }
        condition.unlock()
        if shouldFail { close() }
    }
}
