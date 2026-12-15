# 译页浏览器（WebTranslate）

一个 iOS 网页实时翻译浏览器：打开日语等外语网页，页面文字在原位置实时转换成中文。

## 功能
- 内置浏览器：地址栏、后退/前进/刷新、搜索
- 自动翻译新打开的页面；页面动态加载的新内容也会自动翻译（MutationObserver 监听）
- 原文 / 译文一键切换
- 源语言自动检测，也可手动选（日/英/韩/法/德/西/俄等）；目标语言默认简体中文
- 翻译走 Apple 系统 Translation 框架：设备端翻译，免费、无需 API Key、不用 VPN
  - 首次使用某个语言对时，系统会提示下载语言包，下载后可离线翻译
- 翻译结果带缓存，重复出现的菜单/按钮文字不会重复翻译
- 网页视频转中文（底部「视频字幕」按钮），三种情况自动处理：
  1. 视频带字幕轨（WebVTT 等）：实时把字幕翻成中文，显示在视频下方
  2. YouTube 等播放器字幕：先在播放器里打开 CC 字幕，App 读取字幕文字实时翻译
  3. 无字幕但能拿到视频文件（直链 MP4/HLS）：提取音频 → 语音识别 → 翻译 → 生成同步中文字幕
  4. 没字幕、拿不到文件，但有声音（流媒体/DRM）：自动开启实时听译——
     用 ReplayKit 采集 App 自身播放的声音，实时语音识别成句后翻成中文显示；
     采集失败时自动改用麦克风听外放声音（调大音量、环境安静效果更好）。
     也可在「视频字幕」菜单里手动选实时听译/麦克风听译/停止。
     听译有几秒延迟，源语言默认日语，其他语言先在菜单里选源语言。

## 系统要求
- iOS 18.0 及以上（TranslationSession 需要 iOS 18+；iOS 27.2 可直接用）

## 怎么得到 IPA

### 方式一：GitHub Actions 云端编译（推荐，不需要 Mac）
1. 在 GitHub 新建一个仓库，把本文件夹全部文件上传（包括 `.github/workflows/build-ipa.yml`）
2. 打开仓库的 Actions 页，选 “Build unsigned IPA”，点 Run workflow
3. 编译完成后，在该次运行页面底部的 Artifacts 下载 `WebTranslate-unsigned-ipa`
4. 解压得到 `WebTranslate-unsigned.ipa`，用你自己的方式签名后安装

### 方式二：自己有 Mac
```bash
brew install xcodegen
xcodegen generate
open WebTranslate.xcodeproj
```
在 Xcode 里选你的签名团队后运行到手机，或 Archive 导出。

## 注意
- Bundle ID 在 `project.yml` 里是 `com.example.webtranslate`，签名提示冲突时改成你自己的唯一值再重新编译。
- 本 IPA 是未签名包，必须签名后才能安装；免费 Apple ID 签名一般 7 天过期需续签。
- 只翻译页面正文文字节点，不翻译图片里的文字、输入框内容和代码块。
- 少数网站的文字在跨域 iframe 里，无法翻译（浏览器安全限制）。
