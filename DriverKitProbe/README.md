# TB4117 USB Probe

这是 M 系列 iPad 的 TB-4117 直接 USB 预览。驱动在设备级精确匹配 USB `2BDF:0101`，打开设备，根据描述符选定包含 VideoStreaming 接口 1 的配置，再打开该接口。USB 设备会话在驱动运行期间保留。驱动使用 UVC PROBE/COMMIT 启动批量端点，再把原始 USB 载荷交给 App。App 去除 UVC 载荷头、重组 JPEG 并实时解码。该路径基于同型号模组通过 UVC 发送 JPEG 的实测。[实测源码](https://github.com/vilicvane/hik-tb4117/blob/master/src/lib.rs)

驱动先用同型号实测的 26 字节握手协商 240×320 / 30 fps MJPEG。遇到协商失败或长时间收不到可解码帧，会依次尝试按描述符查询的握手长度、安卓软件请求的 240×320 YUY2 档及描述符中支持的 120×160 MJPEG 档。App 记录协商结果、USB 载荷和 JPEG 解码数量。[同型号实测代码](https://github.com/vilicvane/hik-tb4117/blob/master/src/lib.rs)

如果模组接受过视频 COMMIT，但实时取流失败，App 会通过 USB 设备的控制端点尝试读取一张测温快照，并提供手动刷新。部分固件要求先启动流才接受测温命令，快照能否在实时取流失败时读出也需在目标模组上验证。[USB 设备控制请求](https://developer.apple.com/documentation/usbdriverkit/iousbhostdevice/devicerequest) · [测温协议实测](https://github.com/vilicvane/hik-tb4117/blob/master/src/lib.rs)

## 热像功能

- 在实时画面可用后，调整预览缩放或导出一帧原始 JPEG。
- 在「设备画面设置」读取亮度、对比度、调色板、翻转模式及最高、最低和平均温度的画面叠字开关。写入会保留设备返回的其他配置字段并读回新值。
- 可手动发起平场或背景校正，界面显示设备是否接受请求。
- 「获取测温快照」读取模组的 JPEG 及逐像素温度矩阵。快照显示最高、最低和平均温度，轻点图像可读取该点，支持导出 JPEG 和温度 CSV。

USB 控制使用 ThermalV2，先检查协议版本。不支持的命令或数据布局会显示错误。调色和校正字段参考 Android SDK 的已知布局，测温抓图参考同型号实测。所有新增 USB 操作仍需在目标模组和 iPad 上验证。[ThermalV2 协议记录](https://github.com/vilicvane/hik-tb4117/blob/master/docs/hcusb-uvc-protocol.md)

## 编译

```sh
xcodebuild build -project TB4117USBProbe.xcodeproj -scheme TB4117USBProbe \
  -configuration Debug -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
```

GitHub Actions 同时验证驱动扩展被嵌入 iPad App。

## 真机开发签名

在同一 Apple Developer 团队内使用下列两个显式 App ID，为已登记的 M4 iPad 和所选 Apple Development 证书生成描述文件。

| Target | App ID | 所需能力和描述文件 |
| --- | --- | --- |
| 宿主 | `com.jiangnangenius.tb4117usbprobe` | DriverKit Communicates with Drivers，iOS App Development |
| 驱动 | `com.jiangnangenius.tb4117usbprobe.driver` | DriverKit (development)，DriverKit USB Transport (development)，DriverKit App Development |

工程接受 `DEVELOPMENT_TEAM`、`CODE_SIGN_IDENTITY`、`TB4117_HOST_PROFILE` 和 `TB4117_DRIVER_PROFILE`。后两个值分别为宿主和驱动描述文件的 UUID 或名称。签好的 App 安装后，点 App 内的「打开驱动设置」，进入系统列出的「驱动程序」并启用 TB4117 USB Probe。重新插拔模组，再在 App 点「开始预览」。如果没有画面，复制诊断可定位到匹配、打开 USB 设备、读取与选定 USB 配置、打开视频接口、UVC 协商、接收载荷或 JPEG 解码。

[Apple iPadOS DriverKit 指南](https://developer.apple.com/documentation/driverkit/creating-drivers-for-ipados) · [Apple DriverKit 开发描述文件](https://developer.apple.com/help/account/provisioning-profiles/create-a-driverkit-development-provisioning-profile/) · [同型号的 USB 协议参考](https://github.com/vilicvane/hik-tb4117/blob/master/docs/hcusb-uvc-protocol.md)
