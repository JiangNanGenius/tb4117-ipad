# TB4117 USB Probe

这是 M 系列 iPad 的 TB-4117 直接 USB 预览。驱动在设备级精确匹配 USB `2BDF:0101`，打开设备，根据描述符选定包含 VideoStreaming 接口 1 的配置，再打开该接口。USB 设备会话在驱动运行期间保留。驱动使用 UVC PROBE/COMMIT 启动批量端点，再把原始 USB 载荷交给 App。App 去除 UVC 载荷头、重组 JPEG 并实时解码。该路径基于同型号模组通过 UVC 发送 JPEG 的实测。[实测源码](https://github.com/vilicvane/hik-tb4117/blob/master/src/lib.rs)

驱动先用同型号实测的 26 字节握手协商 240×320 / 30 fps MJPEG。遇到协商失败或长时间收不到可解码帧，会依次尝试按描述符查询的握手长度、安卓软件请求的 240×320 YUY2 档及描述符中支持的 120×160 MJPEG 档。App 记录协商结果、USB 载荷和 JPEG 解码数量。[同型号实测代码](https://github.com/vilicvane/hik-tb4117/blob/master/src/lib.rs)

实时预览只协商和读取视频。真机在 0.7.3 自动尝试旧控制协议后出现断流，0.7.4 停用这条控制路径。0.7.5 在视频协商收到设备未响应时停止试档，复位一次 USB 总线，等新驱动注册后从首选档重新协商。复位后仍无响应时可让模组断电后重新插入。测温快照由「获取快照」发起。[USB 总线复位](https://developer.apple.com/documentation/usbdriverkit/iousbhostdevice/reset) · [测温协议实测](https://github.com/vilicvane/hik-tb4117/blob/master/src/lib.rs)

## 热像功能

- 热像、后摄和融合都可拍 JPEG 或录制 H.264 MP4。「相机设置 → 拍摄」可同时保存融合成片和两路整幅原片。同组视频采用相同时间轴，可在「最近拍摄」播放和导出。
- 「相机设置 → 成像风格」可调整本地亮度、对比度和缩放。后摄支持实际设备提供的点按对焦、测光和曝光补偿。
- 出图后在「相机设置 → 模组模式」点「读取模组」。确认控制通道后，App 读取亮度、对比度、调色板、翻转和模组温度叠字开关。若伪彩只有写入路径，可切换白热或黑热，再打开模组原始热像核对。
- 手动确认控制通道后，可在「相机设置」分别开启中心温和最高温。实时读数来自模组的区域测温命令，中心温取中心的小区域，最高温覆盖模组整个视野。融合画面只在热点位于裁切范围内时标点。
- 融合从热像输入提取相对热强度，再生成整幅铁红、暖金、蓝橙、白热或黑热画面。后摄提供纹理细节和热像边缘插值的参考。可切换到局部高亮，或者在热像模式查看模组原始画面。
- 「相机设置 → 成像风格 → 热像输入」可指定白热、黑热或铁红／蓝紫。自动识别支持相符的彩色阶及设备已回读的灰阶极性。逐像素温度和坐标由「抓取融合温度图」使用模组温度矩阵提供。
- 模组固定后，可在约 0.5 米和 2 米处各选四组两路可见的标点。相邻轮廓相互支持时，修正量在空间上连续过渡。弱纹理处沿用校准位置并减弱可见光细节。成片、录制、热点和测温点选使用同一坐标映射。
- 可手动发起平场或背景校正，界面显示设备是否接受请求。
- 「获取测温快照」读取模组的 JPEG 及逐像素温度矩阵。快照显示最高、最低和平均温度，轻点图像可读取该点，支持导出 JPEG 和温度 CSV。

出帧后，手动读取模组会查询 USB 扩展单元的版本。收到有效 `2.0` 签名时使用 `Uvc20`。收到全零或其他未知签名时，探测到此结束。USB 诊断显示接口、请求、实际长度、回包和缓冲更新状态。更新 App 后拔插模组可重新加载驱动。[ThermalV2 协议记录](https://github.com/vilicvane/hik-tb4117/blob/master/docs/hcusb-uvc-protocol.md)

协议 9 会在诊断中报告配置时已读取的 `bcdDevice`、UVC 版本、处理单元能力及扩展单元 GUID 和控制位图，并记录首个非零 JPEG 尾部的短样本。尾部样本需要与已知帧格式或成功的 Android USB 交易对照，才能判断是否含有测温数据。

核对了公开的 UHikCamera 1.0.330 安装包。调色板由 `USB_SetImageEnhancement` 写入模组。Android 相机页列出的白热、黑热分别用编号 1、2，其他伪彩用 10–22。实时预览回调以图像解码，独立的测温快照包含温度矩阵。「更多」报告可读到的模组码流编码编号。该版本的 Android 预览路径里未看到深度输出。[UHikCamera 1.0.330 记录](https://www.pgyer.com/app/build/52657015e1f1813def48667ace5c6ea2)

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
