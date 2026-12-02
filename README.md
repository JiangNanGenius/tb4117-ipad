# TB4117Probe

用 iPadOS 17 或更新版本诊断 TB‑4117 的外接 UVC 视频。工程和共享 scheme 均为 `TB4117Probe`。

## 测试步骤

1. 接上 TB‑4117，打开 App 并授予相机权限。从外接摄像头列表选择 HIK 摄像头。
2. 先试系统默认，再按 App 列出的档位试 `120×160 / 25 fps`、`240×320 / 30 fps` 和其他可选组合。切换后等实收帧率出现。若几秒内没有任何画面，记录「无画面」。
3. 逐档记录「正常」「花屏」或「无画面」。用「保存一帧」把当前预览所用的图像保存为全尺寸 PNG。用「复制诊断」导出本次 App 运行的档位、实际采样及观察记录。
4. 拔插一次，再试从后台回到前台，确认能重新出图。所有档位都异常时，保留报告并在连接同一台模组的主机上抓取 UVC 线上帧。

App 从 AVFoundation 读取生效的输入格式，从每个样本的 `CVPixelBuffer` 读取输出格式与尺寸，按收到视频缓冲的频率计算实收帧率。输入 FourCC 也可能已经过 iPadOS 映射。需要确认 USB 线上是 JPEG 还是裸 YUY2 时，应检查 UVC PROBE/COMMIT 和重组后的完整帧。[Apple 外接摄像头说明](https://developer.apple.com/videos/play/wwdc2023/10106/)

## 构建

GitHub Actions 在 `macos-26` runner 上使用 iOS SDK 执行无签名构建。也可在装有 Xcode 的 Mac 上运行同一命令。

```sh
xcodebuild build -project TB4117Probe.xcodeproj -scheme TB4117Probe \
  -configuration Debug -destination 'generic/platform=iOS' CODE_SIGNING_ALLOWED=NO
```

开发签名使用包含测试 iPad 的描述文件和匹配的 Apple Development 证书，App ID 默认为 `com.jiangnangenius.tb4117probe`。签名材料及测试 IPA 通过私有渠道流转。[Apple 开发描述文件](https://developer.apple.com/help/account/provisioning-profiles/create-a-development-provisioning-profile/) · [Apple 真机安装](https://developer.apple.com/documentation/xcode/distributing-apps-to-your-development-devices)
