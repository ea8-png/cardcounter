# 为什么这里给不出 IPA，以及巨魔路线怎么走

## 硬事实：编译这步省不掉

IPA 是 iOS 二进制，编译必须有 **macOS + Xcode**。当前会话在 Windows 上，
无法运行 `xcodebuild`，所以我在这里编不出可安装的 IPA。
巨魔（TrollStore）是**安装器/签名器**，能把 IPA 永久装到手机上，
但它**不能把 Swift 源码变成 IPA**。所以流程必然是：

> 源码（我已给全）→ 在 Mac / GitHub Actions 编译一次 → IPA → 巨魔安装

## 巨魔路线可行，而且是最优解（纠正之前的判断）

之前我写过"TrollStore 伪签名下广播扩展大概率加载不了"——这个结论**没有确凿依据，是过度保守的判断**，在此纠正。理由：

- TrollStore 的核心机制（CoreTrust bug）就是让 iOS 把伪签名的二进制当系统信任的装；
- 官方 README 明确说：**安装时会保留 IPA 内二进制的 entitlements**（用 ldid 伪签注入的那些），
  而广播扩展与主 App 通信只需要一个 App Group entitlement，它**不在 TrollStore 的禁用清单里**
  （禁用的是 `dynamic-codesigning`、`com.apple.private.cs.debugger`、`com.apple.private.skip-library-validation` 三项）；
- 广播扩展靠 `pluginkit` 注册到系统录屏面板，这不在 TrollStore"做不到"的清单里
  （那份清单是：注入系统进程、spawn launch daemon、获取 platformization）。
- 相比免费 Apple ID 签名（7 天一签、要重新打开），巨魔装完永久有效、无重签烦恼。

**唯一需要实测的点**：不同 iOS 版本对"伪签名的 app 里嵌的广播扩展是否被系统录屏面板列出"表现可能不同。
装上后到控制中心长按录屏，看列表里有没有"记牌器录屏"即可确认。若没有，见文末兜底。

## 怎么编译出巨魔能装的 IPA

### 路线 A：自己有 Mac
```bash
cd ios && ./build_ipa.sh
# 脚本自动装 xcodegen / ldid，产出 build/CardCounter.ipa
```
脚本做了三件关键的事（缺一不可）：
1. 用 `generic/platform=iOS` 编**真机 arm64** 版本（不能用 Simulator，否则真机装不上）；
2. 用 `xcodebuild build` 而非 `archive`，绕开 archive 对 app extension 的签名前置检查；
3. 用 **ldid 伪签注入 App Group entitlements** 到主 App 和扩展两个二进制——
   不签名编译时 entitlements 不会自动嵌入，漏这步扩展和主 App 就无法通信。

### 路线 B：GitHub Actions 云端编译（无 Mac）
把 `ios/` 整个目录推到 GitHub 仓库，workflow 已备好：`.github/workflows/build.yml`。
触发后在 macos-14 runner 上编译+ldid 伪签，Artifacts 里下载 `CardCounter-TrollStore`。

### 路线 C：找有 Mac 的朋友
把 `ios/` 目录给他，跑路线 A 的两行命令即可。

## 装上后怎么验证 / 兜底

1. 巨魔安装 IPA → 桌面出现"记牌器"。
2. 控制中心长按录屏 → 列表里应出现"记牌器录屏"扩展 → 开启。
3. 打开 App，看记牌器数字是否随出牌变化。

若录屏面板里**没有**扩展：
- 确认 IPA 是路线 A/B 编的（含 ldid 伪签），而不是旧的模拟器版本；
- 确认 iOS 版本在 TrollStore 支持范围内（14.0–16.6.1 / 16.7 RC / 17.0）；
- 若仍不行，可退回免费 Apple ID 签名路线（Xcode 勾 Automatic signing，7 天一签），
  或改用越狱 tweak 注入方案——这是系统层面限制，与代码无关。

## 与游戏本身的硬限制（巨魔也绕不过）

- 游戏若开启 secure/防录屏保护，录屏拿到黑屏，任何代码方案都不行。
- 广播扩展内存上限约 50MB，所以扩展里只做降采样+JPEG，识别放主 App。
- 普通 App 不能在游戏上直接画悬浮窗，PiP 只能悬浮、位置由系统控制，不能像素级盖住游戏 UI。
