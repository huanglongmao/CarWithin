# WHM（五羊本田）试装包 · NWZ150 / NWT150

从本目录在安装了完整 Xcode、iPhoneOS SDK 和 Python 3 的 Mac 上执行下面的命令。

```sh
bash Tools/build_unsigned_ipa.sh
```

产物是 `build/CarWithin-WHM-unsigned.ipa`，供后续自签。脚本使用 Release 配置和真机 SDK。要单独执行车型和本地模拟仪表测试，在 Mac 上运行 `bash Tools/test_motorcycle.sh` 和 `bash Tools/test_tailing.sh`。

## 首次试装

1. 按自己的签名方式安装 IPA。iOS 安装签名与本机 CarPlay 使用的配件身份彼此独立。源码不附带配件身份材料。请按 [上游源码构建说明](SOURCE-BUILD.md) 使用自己有权使用的身份并确认本机 CarPlay 能出画。
2. 在仪表「手机互联」选择苹果，iPhone 依照仪表提示加入热点。在 CarWithin 的「Wi-Fi 与网络」保存这个网络，并允许访问本地网络。
3. 在「设置 → 当前输出 → 五本」按实车选择「NWZ150（实验）」或「NWT150（实验）」，启动 CarPlay。默认查找仪表发布的 EasyConn 服务。查找超时且手机处于台架已验证的 192.168.49.0/24 网段时，App 自动尝试 192.168.49.1:10930。也可以在「输出设置」手动填仪表 IP（本台架为 192.168.49.1，不带端口）以跳过发现。更换网络后重新核对地址。
4. 在仪表确认是否看到 CarPlay 且画面随手机操作更新。首次测试在前台进行，声音使用 iPhone 或蓝牙。若手机已出画但仪表未出画，请保留仪表软件版本与 App 诊断日志中服务发现、TCP 回连、媒体协商、首帧各阶段的结果；分享前隐去设备标识与网络信息。

## 连上仪表热点后自动投屏

适用于 `whm` 分支的所有 iPhone 仪表车型。先按手动流程确认所选车型能出画，并在 iPhone「设置 → 无线局域网」加入一次仪表热点，打开该网络的「自动加入」。CarWithin 保存的 Wi-Fi 预设名称要和热点完全一致。车辆需要蓝牙配对或在仪表上打开互联页面的，先完成对应步骤。

1. 在 CarWithin「设置 → 仪表自动启动」开启「连接当前 Wi-Fi 预设后启动」，选好车型和 Wi-Fi 预设，返回首页。
2. 普通自签安装在「快捷指令 → 自动化」添加「无线局域网」触发器，选择加入该仪表热点。在系统提供此选项时选择「立即运行」。
3. 添加「获取网络详细信息」，取 Wi-Fi 的「网络名称」。再添加 CarWithin 的「按当前 Wi-Fi 预设投屏」，用上一步的结果填写「当前 Wi-Fi 名称」。允许系统请求的权限。下次 iPhone 自动加入热点，快捷指令会打开 CarWithin，预设匹配后启动当前车型。锁屏时系统可能要求先解锁。
4. 如果自己编译并用包含 Access WiFi Information 能力的描述文件签名，可在 Xcode 构建设置使用 `TDS_WIFI_NAME_DETECTION=YES`、`TDS_WIFI_ENTITLEMENTS=App/TDSCarKit.entitlements`，并允许使用 App 期间的精确定位。此配置下，保持 App 在首页即可检测已连接的 Wi-Fi。若还希望从其他 App 切回 CarWithin，可以继续使用上述自动化。

五本 NWZ150 / NWT150 还可以选「收到仪表应答后启动」。普通自签也可使用这个选项，只需让 CarWithin 留在首页。App 优先使用手填 IP；留空时查找 EasyConn 服务并使用其通告端口，超时后在已知五本热点网段尝试 `192.168.49.1:10930`。收到有效的 iOS PXC 应答才启动。春风 5/6.2 寸、极核、九号、台铃 4.3 寸和首驱也提供此入口，各用自己的探测方式。选择按应答启动时，同协议的其他仪表也可能应答；要限定某个热点，请选按预设启动。

两种方式默认关闭，启用其中一种会关闭另一种。手动停止后，首页会暂停同一连接的自动启动；重新加入热点触发快捷指令、检测到离网后重连，或重新打开开关均可重试。

## 实现与验证范围

两款车使用 WHM `whm` 配置，通过 iOS PXC 会话投 H.264。两款的 CarPlay 源画面初始设为 816×480、30 FPS。仪表在 TCP 10711 的媒体配置消息 `0x10` 上报投屏宽高，手机按此值配置编码器，并在 `0x11` 回显尺寸。当前支持横向或正方形、宽高均为偶数、最大 1920×1080 的画布。宽高比不同时画面等比居中，触点按同一显示区域换算。

## 新增 WHM 车型

WHM 系列共用一套 `whm` 协议实现，新增车型只需登记型号，不需要复制协议代码：

1. `App/TailingDisplayProfile.swift` 的 `WHMModel` 增加 case，rawValue 即仪表上显示的品牌型号名（同时用于日志和界面文案）。
2. `App/MotorcycleProfile.swift` 增加对应 `MotorcycleProfile` case，`transport` 返回 `.whm(.新型号)`；宽高、标题、说明都由 `WHMModel` 派生，无需重复填写。
3. 若该车型的发现方式或画布初始值与 NWZ150 不同，在 `MotorcycleProfile` 里覆盖 `width` / `height`，或在 `TailingDisplayProfile.preferredSize` 按型号分支。
4. `Tools/MotorcycleProtocolSmoke.swift` 补一条型号断言，`bash Tools/test_motorcycle.sh` 与 `bash Tools/test_tailing.sh` 应全绿。

`TailingConnection` 里的五本共用逻辑走 `profile.isWHM`，日志统一打印 `dashboard`（即型号名），因此新增车型会自动带上 `0x10630` / `0x10430` / `0x103b0` / `0x10200` / `0x103e0` / `0x10690` 全部回执与触摸反控。

NWZ150 台架已有 816×480 实测。NWT150 旧日志停在媒体配置之前，实际宽高仍待实车上报。两款车收到天气查询时回 `0x10631` 空载荷确认，收到 GPS 查询时回 `0x10431` 并明确标记当前无有效定位。此版本提供协议回执；仪表上的实时天气和手机定位数据需要另行接入。

NWT150 还会发送车辆信息和 OTA 服务请求。车辆信息 `0x102b0` 是单向上报。收到 OTA 服务请求时，App 在原控制连接回显请求标识并发送空载荷 `0x104a1`。复测请选择「五本 → NWT150」，在诊断里查看「已确认 OTA 服务请求 0x104a0 → 0x104a1」，然后看 TCP 10711 是否出现「媒体控制首条完整消息 0x0010」、仪表报告尺寸和首帧。
