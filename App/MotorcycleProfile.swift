import Foundation

/// Stable IDs are saved independently of menu order. All added profiles await CarWithin road tests.
enum MotorcycleProfile: String, CaseIterable {
    case cfmoto700MT, cfmoto800MT, cfmoto675SRR, benelliTRK, vogeDS800X, zontes368E, zontes368G, zontes703RR, qjSRT550
    case kove625X, moriniXCape1200, kove450Rally, kove800X, shouqu, koveInstrument, ns150la, sundiroNS125LA, ns150gx25
    case zongshenRT150E, nwz150, nwt150

    enum Transport: Equatable { case easyConn, whm(WHMModel), yunmo, thinkerRide, shouqu, erya }
    var transport: Transport {
        switch self {
        case .nwz150: return .whm(.nwz150)
        case .nwt150: return .whm(.nwt150)
        case .koveInstrument: return .erya
        case .shouqu: return .shouqu
        case .kove625X, .moriniXCape1200: return .yunmo
        case .kove450Rally, .kove800X: return .thinkerRide
        default: return .easyConn
        }
    }
    var whmDisplayProfile: TailingDisplayProfile? {
        guard case let .whm(model) = transport else { return nil }
        return .whm(model)
    }
    var title: String {
        if case let .whm(model) = transport { return model.rawValue }
        let names: [Self: String] = [
            .cfmoto700MT: "春风 700MT-ADV", .cfmoto800MT: "春风 800MT", .cfmoto675SRR: "春风 675SRR",
            .benelliTRK: "贝纳利 TRK 502/702/702X", .vogeDS800X: "无极 DS800X", .zontes368E: "升仕 368E",
            .zontes368G: "升仕 368G", .zontes703RR: "升仕 703RR", .qjSRT550: "钱江 SRT550",
            .kove625X: "凯越 625X", .moriniXCape1200: "摩托莫里尼 X-Cape 1200",
            .kove450Rally: "凯越 450 Rally", .kove800X: "凯越 800X", .shouqu: "首驱 480×208", .koveInstrument: "凯越仪表",
            .ns150la: "新大洲本田 NS150LA",
            .sundiroNS125LA: "本田 NS125LA 5 寸",
            .ns150gx25: "NS150GX（25 款）",
            .zongshenRT150E: "赛科龙 RT150E 5 寸"]
        return CWL(names[self]!)
    }
    var menuTitle: String { self == .shouqu || self == .kove625X || self == .ns150gx25 ? title : title + CWL("（实验）") }
    var width: Int {
        if let profile = whmDisplayProfile { return profile.preferredSize.width }
        switch self { case .sundiroNS125LA: return 800; case .zongshenRT150E: return 480; case .shouqu: return 960; case .kove625X, .koveInstrument: return 640; case .moriniXCape1200: return 1024
        case .kove450Rally: return 1280; case .kove800X: return 600; case .ns150la: return 896; case .ns150gx25: return 1600; default: return 1280 }
    }
    var height: Int {
        if let profile = whmDisplayProfile { return profile.preferredSize.height }
        switch self { case .sundiroNS125LA: return 480; case .zongshenRT150E: return 720; case .shouqu: return 416; case .kove625X, .koveInstrument: return 480; case .moriniXCape1200: return 464
        case .kove450Rally: return 640; case .kove800X: return 1024; case .ns150la: return 768; case .ns150gx25: return 700; default: return 720 }
    }
    var fps: Int { transport == .shouqu ? 5 : (transport == .yunmo || transport == .erya) ? 10 : 30 }
    /// 本田车机固定把自己放在 P2P 网关位。
    var defaultAddress: String {
        if self == .sundiroNS125LA { return "192.168.13.1" }
        if self == .zongshenRT150E { return "" }
        return transport == .yunmo ? "192.168.4.1" : ""
    }
    var byteCatBLE: Bool { self == .kove450Rally }
    var detail: String {
        switch transport {
        case .erya: return CWL("Erya · JPEG · 目标 10 FPS · 尺寸由仪表协商")
        case .shouqu: return CWL("480×208 · JPEG · 目标 5 FPS · 仪表逐帧拉取")
        case .easyConn, .whm: return CWL("EasyConn / PXC · H.264 · 尺寸由仪表协商")
        case .yunmo: return CWL("Yunmo · JPEG · 目标 10 FPS · 尺寸由仪表协商")
        case .thinkerRide: return "ThinkerRide · H.264 · \(width)×\(height) · 30 FPS"
        }
    }
    var instructions: String {
        if case let .whm(model) = transport {
            return CWL("在 {1} 仪表的「手机互联」选择苹果，按仪表提示让 iPhone 加入仪表热点，再启动 CarPlay。默认通过局域网发现仪表，也可填写仪表 IP。声音沿用 iPhone 或蓝牙。", [model.rawValue])
        }
        var text = self == .shouqu ? CWL("首驱 480×208 已收到实车投屏成功反馈。先让 iPhone 加入仪表 Wi-Fi，启动仪表互联页面，再在这里启动 CarPlay。声音沿用 iPhone 或蓝牙。") : CWL("此车型尚未通过 CarWithin 实车验证。先让 iPhone 加入仪表 Wi-Fi，启动仪表互联页面，再在这里启动 CarPlay。声音沿用 iPhone 或蓝牙。")
        if self == .kove625X {
            return CWL("已收到凯越 625X 实车出画反馈。先打开仪表互联页面，让 iPhone 加入仪表 Wi-Fi，再启动 CarPlay。")
        }
        if self == .koveInstrument {
            text += "\n" + CWL("适用于官方凯越 App 的 Wi-Fi 仪表方案，尚未确认具体车型。先手动加入仪表 Wi-Fi，IP 与端口按仪表二维码填写；默认画面端口 11111、控制端口 11113。仅支持 JPEG 420，暂不包含蓝牙配网、二维码扫描和车把控制。测试后请导出诊断日志，并反馈车型、仪表固件及官方 App 是否能投屏。")
        }
        if self == .shouqu {
            text += "\n" + CWL("在系统设置加入 DIRECT-WJMT_ 开头的仪表 Wi-Fi，并核对 Wi-Fi 预设。IP 留空尝试本机网段 .1，失败时填写仪表实际地址。首次先前台测试；480×208 是投屏区域，仪表英寸数尚待确认。")
        }
        if self == .ns150la {
            text += "\n" + CWL("在系统设置加入 DIRECT-go-SDH- 开头的仪表 Wi-Fi。仪表 IP 留空时使用本机网段 .1。投屏窗口为 448×384，使用 iPhone 操作 CarPlay。")
        }
        if self == .sundiroNS125LA {
            text += "\n" + CWL("适用 2025/2026 款 NS125LA ABS 版 5 寸 TFT；CBS 版是普通液晶仪表，没有视频通道，不适用。先在系统「设置 → WLAN」加入仪表热点 DIRECT-LA-xxxxxx（默认密码 12345678），在仪表上打开投屏页面，再在这里启动 CarPlay。仪表地址 192.168.13.1，画面按 800×480@30 协商。若连上就断，先强制退出官方「新大洲本田」App：它常驻占用 10920–10922 端口。iOS 没有 Wi-Fi Direct，只能加入车机热点，不能静默 P2P。")
        }
        if self == .ns150gx25 {
            return CWL("已通过新大洲本田 NS150GX（25 款）实车投屏验证。先在系统设置加入 DIRECT-go-SDH- 开头的仪表 Wi-Fi 并退出原厂新大洲本田 App，打开仪表手机互联页面，再在这里启动 CarPlay。仪表 IP 留空时自动取本机网段 .1（默认 192.168.49.1）。投屏窗口为 800×350，声音沿用 iPhone 或蓝牙，使用 iPhone 操作 CarPlay。")
        }
        if self == .zongshenRT150E {
            text += "\n" + CWL("赛科龙 RT150E（宗申 RT1E 5 寸 TFT，亿连 CarbitLink）：加入仪表热点 ZS_xxxx，仪表停在二维码互联页约 10 秒，强杀赛科龙 App 后启动。画面按仪表上报的 480×720@24 竖屏输出。")
        }
        if transport == .thinkerRide { text += "\n" + CWL("先扫描并选择自己的仪表蓝牙。连接会执行配对和投屏启停，请按仪表提示确认。") }
        if self == .kove450Rally { text += "\n" + CWL("连接过程中，在仪表上长按向上键开启投屏。") }
        if self == .cfmoto675SRR { text += "\n" + CWL("部分固件使用 Wi-Fi Direct；需先确认 iPhone 能加入仪表网络，不能保证所有固件可用。") }
        if self == .zontes368G || self == .zontes703RR || self == .kove800X { text += "\n" + CWL("上游仍有部分功能或车型兼容性未确认，车把控制尚未接入。") }
        return text
    }
    var pxcProfile: CfmotoProfile {
        if self == .zongshenRT150E {
            return .init(width: 480, height: 720, fps: 24, bitrate: 4_194_304,
                         label: title, discoversEasyConn: true, pxcVariant: .ns125la,
                         packageOverride: "net.easyconn.carman.easyride")
        }
        if self == .sundiroNS125LA {
            // 实车：800×480，wantFps=0，按 24 FPS 编；bitRate 请求 4 194 304。
            return .init(width: 800, height: 480, fps: 24, bitrate: 4_194_304,
                         label: title, discoversEasyConn: true, pxcVariant: .ns125la)
        }
        let variant: PxcConnection.Variant
        let bitrate: Int
        switch self {
        case .ns150la: variant = .ns150la; bitrate = 4_000_000
        case .ns150gx25: variant = .ns150gx25; bitrate = 4_000_000
        default: variant = .standard; bitrate = 3_500_000
        }
        return .init(width: width, height: height, fps: 30, bitrate: bitrate,
                     label: title, discoversEasyConn: true, pxcVariant: variant)
    }
}
