# TB4117 USB Probe

这是 M 系列 iPad 的独立 USB 诊断 App。扩展匹配 `2BDF:0101` 的 VideoControl 接口 0。驱动匹配时短暂打开接口，使用 ThermalV2 的只读版本查询请求 `GET_LEN` 和 `GET_CUR`，随后关闭接口。宿主通过一个固定的 UserClient 方法读回诊断。日志可区分未找到驱动服务、UserClient 打开失败、USB 接口打开失败和设备请求失败。

该版本只验证控制接口。获取热像需要另行验证视频流接口及端点，并对同一模组的原始帧做格式检查。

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

工程接受 `DEVELOPMENT_TEAM`、`CODE_SIGN_IDENTITY`、`TB4117_HOST_PROFILE` 和 `TB4117_DRIVER_PROFILE`。后两个值分别为宿主和驱动描述文件的 UUID 或名称。签好的 App 安装后，在「设置 → 通用 → 驱动程序」启用 TB4117 USB Probe，重新插拔模组，再在 App 点「检查 USB 驱动」。切换驱动后，可以对照普通 TB4117Probe 的 AVFoundation 结果，判断系统 UVC 路径是否仍可接入。同一块模组的真机匹配和并行使用均待验证。

[Apple iPadOS DriverKit 指南](https://developer.apple.com/documentation/driverkit/creating-drivers-for-ipados) · [Apple DriverKit 开发描述文件](https://developer.apple.com/help/account/provisioning-profiles/create-a-driverkit-development-provisioning-profile/) · [同型号的 USB 协议参考](https://github.com/vilicvane/hik-tb4117/blob/master/docs/hcusb-uvc-protocol.md)
