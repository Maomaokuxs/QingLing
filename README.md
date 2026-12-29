# 清聆（QingLing）

以音乐整理为中心的 Android 本地音乐播放器。

## 功能

### 整理

- **重复识别**：标题与歌手归一化、时长锚定、标题模糊匹配、分层文件指纹（快速预筛 → 粗筛 → 全哈希定案）逐层递进，跨格式、转码副本也能认出
- **版本细分**：Live、Demo 与不同语言版本自动分开，不与原版混组
- **音质评估**：按格式与真实码率评分，每组自动勾选较差版本，保留最佳；不确定的组永不自动勾选——宁可漏过，不可误删
- **假无损检测**：频谱分析识别由有损转制的假 FLAC
- **待完善**：无封面、无歌词、标签不全、疑似假无损分组列出，可逐首跳 Lyrico 编辑，回来重扫自动划掉
- **歌词去重**：内容相同的 `.lrc` 只留一份，优先保留歌曲旁同名文件
- **回收站**：删除先备份进回收站，可恢复、撤销一批、看删除记录、导出清单；数据放在 `Download/清聆/`，卸载不丢，也可自定义存放目录

### 播放

- **曲库**：歌曲 / 专辑 / 艺术家 / 文件夹 / 歌单顶部标签切换，拼音首字母索引，正在播放定位
- **搜索**：底部搜索框贴键盘升起，输入即搜歌名、歌手、专辑与拼音首字母，命中高亮，点歌插入当前播放之后立即播放且不清空队列
- **歌单**：收藏「我喜欢」与自建歌单，曲库整页横滑边栏切换；支持 M3U8 / M3U / JSON 导入导出
- **播放队列**：查看、拖动排序、左滑移除、长按设为下一首
- **歌词**：同目录 `.lrc` 优先，其次内嵌歌词（MP3 USLT、FLAC LYRICS、M4A ©lyr）；逐字高亮扫过，双语 / 译文 / 注音同时间戳成组高亮；支持 UTF-8、UTF-16、GB18030 编码
- **播放模式**：顺序、随机、列表循环、单曲循环合一轮换；睡眠定时；响度标准化把每首歌音量拉平
- **状态恢复**：记录上次队列、当前歌曲与进度，下次进入恢复暂停态，不自动播放
- **通知栏**：封面、播放控制、模式切换与关闭；可选不被其他应用播放打断

### 外观

- 白表面 + 单一高亮色，六色手动切换，深浅色模式
- MiSans 字体、MingCute Filled 实心图标
- 封面拖动倾斜反光，播放页流光背景可选
- 按压膨大、胶囊标签弹性动画，内容不满屏时完全静态

## 扫描与安全

- 只有完整扫描的结果才生效：取消、失败或中途杀进程都不会覆盖上次完整结果
- 增量扫描按路径、修改时间与大小比对，只处理变化的文件；指纹结果缓存，未变文件零重算
- 删除走回收站备份后才删原文件，系统确认取消会自动回滚
- 更新下载严格校验 SHA-256，校验不过不安装

## 构建

需要 Flutter 3.50.4（Dart 3.14.4）与 Android SDK 36。

```bash
flutter pub get
flutter build apk --release --target-platform android-arm64
```

正式签名配置放在仓库外（`~/.config/qingling/signing/key.properties`），缺失时 release 构建会直接失败；自行构建请换成自己的签名。

## 权限

- `READ_MEDIA_AUDIO`（Android 13+）/ `READ_EXTERNAL_STORAGE`（Android 12 及以下）：读取本地音乐
- `POST_NOTIFICATIONS` 与前台服务：后台播放通知
- `REQUEST_INSTALL_PACKAGES`：应用内下载更新后调起安装
- 删除文件经系统确认弹窗授权

最低支持 Android 10。

## 感谢

清聆的界面风格参照 [FlClash](https://github.com/chen08209/FlClash)，组件基于其作者的 [prism_ui](https://pub.dev/packages/prism_ui)；图标来自 [MingCute](https://www.mingcute.com/)，字体为 MiSans；单曲标签编辑与 [Lyrico](https://github.com/Replica0110/Lyrico) 联动；播放基于 [just_audio](https://pub.dev/packages/just_audio) 与 [audio_service](https://pub.dev/packages/audio_service)。完整依赖与许可见应用内「关于 → 开源许可」。

## 许可证

GPL-3.0，见 [LICENSE](LICENSE)。
