# 分图匣 · HarmonyPhotoSort

当前源码版本 **0.8.10（版本号 41）**，发布包已准备。应用市场在架版本为 0.8.9。可在应用市场搜索「分图匣」。

面向 HarmonyOS 的本地照片整理应用。通过系统选图器批量选图，在设备端识别文字和画面，然后按用户定义的类别整理。可逐张改组、将各分类归档到已有相册，或手动标记照片并在确认后移到系统图库的「最近删除」。

照片、OCR 文本和分类结果在设备端处理。相册读取、归档和删除受设备授权及签名 Profile 中的图库权限控制。

反馈入口：https://github.com/PeachSu-34/HarmonyPhotoSort/issues

## 功能

- 批量离线分类，支持口语类别、画面识别预设和自定义说明。结果可单张或多选改组，顶部按钮可连续撤销当前批次的改组历史。
- 为每个分类选择已有相册，批量移动整理。
- 移动时先保存并校验目标相册中的独立副本，再请求系统将原图移入「最近删除」。动态照片同时校验静态画面和动态视频，无法完整校验时保留原图。
- 系统删除确认出现时，顶部同步显示移动说明，无需额外点击。
- 缺少图库权限时打开系统授权面板，授权完成后返回当前页面并刷新状态；取消删除不会误报缺少权限。
- 支持多选清理，独立删除操作仍需用户确认。

移动后原图会从来源相册移除，目标副本保留。取消系统确认时原图保留；已经生成的副本可在重试时复用。详见 [更新记录](CHANGELOG.md)。

## 构建

1. 用 DevEco Studio 26.0.0 Release 打开本仓库。工程面向 ARM64，目标 SDK 为 26.0.0，最低兼容版本为 HarmonyOS 6.1.1（API 24）。Windows 下使用纯 ASCII 的工程和 SDK 路径。
2. 如需自然风景分类，从 [MindSpore Lite 官方示例](https://www.mindspore.cn/lite/docs/en/r2.3.0/quick_start/quick_start_c.html) 下载 `mobilenetv2.ms`，放到 `entry/src/main/resources/rawfile/photosort_model/`。预期 SHA-256 为 `5a7ccd53bf92d8b294a703a1302d4230a311b2d19a8d212eedd65ff6838cfa84`。
3. 同步工程后构建 HAP 或 APP。真机调试使用自己的调试签名。验证相册归档和删除时，需为自己的应用标识配置相应的图库读写权限，并在设备端授权。

本仓库不包含开发者签名、私钥、用户照片或内部诊断入口。应用市场发布包使用发布签名；自行构建时请配置自己的证书和 Profile，包含 `ohos.permission.READ_IMAGEVIDEO` 与 `ohos.permission.WRITE_IMAGEVIDEO`。

## 许可证

项目原创代码采用 [MIT](LICENSE)。第三方模型和运行库沿用各自许可证。见 [第三方组件](THIRD_PARTY.md)。
