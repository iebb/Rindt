# 发布流程

## Android 与 Jochen

GitHub Actions 的「Release Rindt and Jochen」工作流（[release.yml](.github/workflows/release.yml)）创建一个 GitHub Release，包含 6 个文件：

- `rindt-<版本>-arm64-v8a.apk`：签名后的 Android 安装包，包名 `pm.sox.rin`
- `jochen-<版本>-linux-x64.tar.gz` 和 `jochen-<版本>-linux-arm64.tar.gz`：分别在 x64 和 arm64 的 Linux runner 上构建的 Jochen 与监听程序，附带配置样例、[Jochen 文档](justcall/README.md)和证书
- 每个文件对应的 `.sha256` 校验文件

发布步骤：

1. 同步两个版本号：`rinkx/pubspec.yaml` 的 `version`（`+` 后的构建号每次递增）和 `justcall/justcall/__init__.py` 的 `__version__`。
2. 提交到 `master`，等待 CI 通过。
3. 推送与版本号一致的标签，例如版本号为 1.0.27 时：

   ```sh
   git tag v1.0.27
   git push origin v1.0.27
   ```

   也可以在 Actions 页面选择 `master`，手动运行工作流并填写对应标签。

工作流先运行 Rindt 和 Jochen 的测试，再构建，并检查 APK 的包名、签名和 ABI。同一标签再次运行时，Release 中的同名文件会被替换。

Android 签名使用仓库 secrets：`ANDROID_KEYSTORE_BASE64`、`ANDROID_KEY_ALIAS`、`ANDROID_KEY_PASSWORD` 和 `ANDROID_STORE_PASSWORD`。请离线备份对应的 keystore：之后的 `pm.sox.rin` 版本必须用同一把密钥签名，才能覆盖安装。

## iOS

iOS 版不在这个工作流中构建，通过 TestFlight 分发，步骤见 [iOS 构建与 TestFlight](rinkx/docs/testflight.md)。
