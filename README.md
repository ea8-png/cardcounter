# 记牌器 · iOS 源码（巨魔 / TrollStore 构建）

用 GitHub Actions 云端编译，无需 Mac，产物 IPA 直接用巨魔安装。

## 怎么用

1. 把本仓库 push 到你的 GitHub 仓库（任意分支）。
2. 打开仓库网页 → **Actions** 标签 → 左侧点 **Build CardCounter IPA (TrollStore)** → 右侧 **Run workflow** → 绿色按钮。
   （或任意 `git push` 也会自动触发）
3. 等待约 3–8 分钟，跑完后点进这次运行，页面底部 **Artifacts** 里有 `CardCounter-TrollStore`，下载解压得到 `CardCounter.ipa`。
4. 用**巨魔（TrollStore）**打开这个 IPA 安装，永久有效。
5. 装好后到控制中心长按录屏，确认列表里出现"记牌器录屏"，开启即可。

> 私有仓库的 Actions 有免费额度限制，自用足够；公开仓库不限量。

## workflow 做了什么

- `macos-14` runner 上装 `xcodegen` 和 `ldid`
- `xcodegen generate` 生成工程
- `xcodebuild build` 编 **真机 arm64**（`generic/platform=iOS`，不是 Simulator）
- **ldid 伪签注入 App Group entitlements** 到主 App 和广播扩展两个二进制
- 打包 IPA 并上传 Artifact

## 本地有 Mac 的话

直接 `./build_ipa.sh`，效果一样。

## 更多

- `为何本机给不出IPA.md`：巨魔路线说明、验证与兜底
- `构建说明.md`：工程结构、识别方案、补模板方法
