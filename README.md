<p align="right"><strong>中文</strong> · <a href="README.en.md">English</a></p>

# Primuse（猿音）

Primuse 是 iPhone、iPad、Mac 和 Apple TV 上的音乐播放器，把本地文件、NAS、音乐与媒体服务器、网盘和 Apple Music 里的音乐放进同一座曲库。它可以听专辑、看逐字歌词、练伴唱，也能订阅播客、按章节听书、收藏网络电台；在外面还能经 Palveni Connect 连回家里的音乐服务器。Primuse 不提供音乐内容，也不托管你的文件。

**[Palveni 知识库 · Primuse 使用手册](https://palveni.com/zh-hans/knowledge?product=primuse)**

第一次使用可以从[连接来源到播放第一首歌](https://palveni.com/zh-hans/knowledge/primuse-kb-end-to-end-workflow-zh-hans)开始。按需查阅[网盘连接](https://palveni.com/zh-hans/knowledge/primuse-kb-connect-cloud-drives-zh-hans)、[歌词与封面匹配](https://palveni.com/zh-hans/knowledge/primuse-kb-metadata-artwork-scraping-zh-hans)、[离线下载](https://palveni.com/zh-hans/knowledge/primuse-offline)或[播放故障排查](https://palveni.com/zh-hans/knowledge/primuse-kb-troubleshoot-playback-zh-hans)。

<p align="center">
  <a href="https://g2.al/1">
    <img src="https://img.shields.io/badge/TestFlight-加入公测-0D96F6?logo=apple&logoColor=white&style=for-the-badge" alt="加入 Primuse TestFlight 公测"/>
  </a>
  <a href="https://apps.apple.com/cn/app/%E7%8C%BF%E9%9F%B3/id6761675450">
    <img src="https://img.shields.io/badge/App_Store-立即下载-007AFF?logo=apple&logoColor=white&style=for-the-badge" alt="在 App Store 下载"/>
  </a>
</p>

## 目录

- [功能概览](#功能概览) · [远程访问（Palveni Connect）](#远程访问palveni-connect) · [应用截图](#应用截图)
- [iPhone 与 iPad](#iphone-与-ipad) · [macOS 桌面版](#macos-桌面版) · [Apple TV 版](#apple-tv-版) · [Apple Watch、CarPlay 与系统集成](#apple-watchcarplay-与系统集成)
- [音乐源](#音乐源) · [播放与格式](#播放与格式) · [歌词与元数据](#歌词与元数据) · [播客、有声书与卡拉 OK](#播客有声书与卡拉-ok) · [发现、电台与个性化](#发现电台与个性化) · [资料库与同步](#资料库与同步)
- [交流反馈](#交流反馈) · [中文更新日志](Docs/CHANGELOG.md) · [English Changelog](Docs/CHANGELOG.en.md)
- [从源码构建](#从源码构建) · [自定义刮削源](#自定义刮削源) · [项目结构](#项目结构) · [架构](#架构) · [许可证](#许可证)

## 功能概览

- **一座曲库，多种来源** — 本地文件、群晖与 QNAP、SMB/WebDAV/SFTP/NFS 等协议、Navidrome/Jellyfin/Plex 等服务器、十多种网盘以及 Apple Music。[音乐源](#音乐源)
- **在外面连回家** — 经 Palveni Connect 访问家里的音乐服务器，不用在路由器上开端口，内容端到端加密。[远程访问](#远程访问palveni-connect)
- **认真对待播放** — 原生高保真解码加 FFmpeg 兼容路径，覆盖 DSD、DTS、APE、CUE 整轨等；无缝播放、智能淡入淡出、均衡器与耳机校准、变速变调
- **歌词与整理** — 逐字歌词、对唱、多语言译文与音译、打轴编辑与歌词海报；从内置来源或自定义规则补全标签、歌词和封面
- **不止音乐** — 播客、有声书、网络电台和卡拉 OK 各有书架与播放页，支持智能速度、文字稿、章节和伴唱评分
- **每台 Apple 设备** — iPhone、iPad、Mac、Apple TV、Apple Watch、CarPlay、小组件、Siri 与快捷指令
- **数据在你手里** — iCloud 同步、局域网互传、家庭共享和资料库备份
- **大曲库** — 十几万首规模的曲库也能流畅启动、浏览和扫描

## 远程访问（Palveni Connect）

[Palveni Connect](https://github.com/chenqi92/palveni-connect/blob/main/README.zh-CN.md) 让 Primuse 在外面也能打开家里的 Navidrome、Jellyfin、SMB、WebDAV 等服务：不需要在路由器上开端口，也不需要公网地址。

- **是音乐源的一条远程访问线路**：排在这个源自己的线路之后（内网地址 → 公网地址或厂商中转 → 另加的地址 → Palveni Connect），在家照旧走内网，前面都连不上时才开隧道；手动选线路时不能把它固定成唯一线路。源的地址不用改，Primuse 在本机开一个回环端口（127.0.0.1），原来的连接经这个端口进入隧道。
- **适用范围**：群晖、威联通、绿联、极空间、飞牛音乐、群晖 Audio Station，Jellyfin、Emby、Plex、Subsonic、Navidrome、Airsonic、gonic、道理鱼、Songloft、Audiobookshelf、Ting Reader，以及 WebDAV、SMB、SFTP、S3、NFS（经隧道固定使用 NFSv4，手动指定 NFSv3 的源不支持）。FTP、网盘、本机文件和 Apple Music 不经隧道；网盘和 Apple Music 本来就能在外面用。
- **各端可用**：iPhone、iPad、Mac 和 Apple TV 各自登录；源的线路条会显示当前是直连还是经中转。

### 三种用法

家里都要运行一个**家庭节点**（`palveni-node`，提供 amd64 与 arm64 的 Docker 镜像），通常装在 NAS 上。它只做转发：不需要公网 IP，不开放入站端口，只转发你在配置里列出的服务。区别在于由谁来运行负责登录和授权的**控制端**：

| 用法 | 适合 | 怎么做 | AI 安装提示词 |
|---|---|---|---|
| 使用默认服务 | 不想自己维护服务器 | 控制端是 Primuse 作者运营的 `connect.palveni.com`。在 Primuse 里用 Primuse AI 登录（需开启并同意内置 AI，且所在地区可用；第一次登录自动建账号），再装家庭节点 | [A](https://github.com/chenqi92/palveni-connect/blob/main/README.zh-CN.md#a-家庭节点使用-connectpalvenicom) |
| 自建控制端 | 想自己掌握账号和中转 | 在自己的服务器上部署控制端，Primuse 里把服务器地址改成它（必须 HTTPS），用控制端上建的账号登录，再装家庭节点 | [C](https://github.com/chenqi92/palveni-connect/blob/main/README.zh-CN.md#c-控制端)，然后 [B](https://github.com/chenqi92/palveni-connect/blob/main/README.zh-CN.md#b-家庭节点使用自建控制端) |
| 增加边缘中转 | 自建控制端，设备分散在不同地方或网络 | 在其他服务器上部署边缘中转，用控制端生成的一次性令牌加入。各端实测到每个中转的延迟，自动使用最近的那个 | [D](https://github.com/chenqi92/palveni-connect/blob/main/README.zh-CN.md#d-边缘中转) |

使用默认服务的步骤：

1. 打开音乐源页的 Palveni Connect（iPhone、iPad 在音乐源页最下面的「远程访问」一栏；Mac 是音乐源页最下面的 Palveni Connect 卡片 ›「管理…」；Apple TV 在音乐源页右侧一列），选择「用 Primuse AI 登录」。
2. 在「添加节点」里生成一次性加入密钥，或者等节点启动后输入它显示的代码。
3. 在 NAS 上运行家庭节点，在 `node.toml` 里列出要开放的服务。可以把提示词 A 交给一个能在 NAS 上执行命令的 AI 助手，它会先问清服务地址和加入方式再动手。
4. 编辑音乐源，在「Palveni Connect」一栏选择节点上的服务。

已经用用户名和密码登录的账号也可以关联 Primuse AI，之后在其他设备上用 Primuse AI 登录就会进入同一个账号。部署细节见 Palveni Connect 的[部署](https://github.com/chenqi92/palveni-connect/blob/main/README.zh-CN.md#部署)和[用 AI 助手安装](https://github.com/chenqi92/palveni-connect/blob/main/README.zh-CN.md#用-ai-助手安装)。

### 连接怎么建立

1. Primuse 向控制端申请访问某个节点上的某个服务，拿到一张有效期 10 分钟的签名授权。
2. Primuse 先经中转连到家庭节点，建立端到端加密的 QUIC 连接，双方在这条连接里交换地址。
3. 两端同时尝试建立直连，成功后连接立即切到直连，中转退出。
4. 网络不允许直连时（例如两端都在严格的 NAT 后面），连接留在中转上。

中转分两种：

- **信令中转**：一直可用，每条连接限速 8 KiB/s，只够建立连接，不传音乐。
- **数据中转**：速度足够播放媒体，默认关闭，由运营方按账号开启，并对每条连接限速（默认 50 Mbit/s）。在音乐源页的 Palveni Connect 里能看到当前账号是否包含数据中转。没有时音乐只经直连传输；账号没有数据中转、在某个网络里又打不通直连时，Primuse 会记住，10 分钟内不再为这个节点开隧道，直接换这个源的其他线路；换了网络，或在 Palveni Connect 页点「刷新」，会马上重试。

隧道不用时会自动关闭：几分钟没有连接就关掉，Primuse 退到后台且没在播放或扫描时也会收起，下次使用时大约一秒内重新建立。回到前台时，Primuse 会先在后台建好在当前网络里用过的隧道，点播放不用等连接。

### 数据与安全

- **内容端到端加密**：隧道在 Primuse 和家庭节点之间加密，控制端和中转只能看到密文，也没有能解开它的密钥。
- **服务端不知道你家在哪**：控制端不保存家庭节点的网络地址，也不保存家里服务的地址和密码；服务地址只写在节点自己的配置里。
- **音乐服务照样要登录**：隧道只提供网络可达。Navidrome、SMB、WebDAV 等仍然使用它们自己的账号密码，这些凭据只在你的设备和家里的服务之间使用，不交给控制端。服务本身用 HTTPS 时，经隧道仍按服务自己的主机名校验证书。
- **账号互相隔离**：节点只属于一个账号，别人只能通过你的分享访问，范围限于分享的服务和期限。
- **设备身份留在本机**：每台设备单独登录，设备密钥只存在本机钥匙串里，不会同步到其他设备。

| 控制端保存 | 控制端不保存 |
|---|---|
| 用户名、密码哈希 | 隧道里传输的任何内容 |
| App 设备和家庭节点的名称、平台和公钥 | 家里服务的地址和密码 |
| 节点名称，以及节点上各服务的标识、名称和类型 | 家庭节点的网络地址（公网和局域网都不保存） |
| 分享记录、审计记录和设备最近出现的时间 | 节点锁的锁密钥和设备证书 |

控制端和中转在连接期间能看到连接来自哪个地址，只在内存里用于限速，不保存；默认日志只按公钥称呼设备和节点，不记录 IP 地址。

访问授权由控制端签发，所以运营方或攻破控制端的人，理论上可以给自己的设备签授权，连到没上锁的节点；上了锁的节点只认主人签过证书的设备。即便如此，他们读不到别人的隧道，家里的服务也仍然要求自己的密码。节点锁是 Palveni Connect 的可选功能，上锁后控制端再也无法授予访问权。Primuse 目前还不会为设备签发这种证书，经 Primuse 访问的节点暂时不要上锁。如果不想依赖任何运营方，可以自建控制端。详见[服务端能看到什么](https://github.com/chenqi92/palveni-connect/blob/main/README.zh-CN.md#服务端能看到什么)和[安全模型](https://github.com/chenqi92/palveni-connect/blob/main/README.zh-CN.md#安全模型)。

## 应用截图

<p align="center">
  <img src="Docs/screenshots/ios/zh-Hans/01-home.jpg" width="160" alt="Primuse 全平台概览"/>
  <img src="Docs/screenshots/ios/zh-Hans/02-appearance.jpg" width="160" alt="本地、NAS 与云盘音乐源"/>
  <img src="Docs/screenshots/ios/zh-Hans/03-songs.jpg" width="160" alt="电台文件夹与标签"/>
  <img src="Docs/screenshots/ios/zh-Hans/04-albums.jpg" width="160" alt="CarPlay、Apple Watch 与 Siri"/>
  <img src="Docs/screenshots/ios/zh-Hans/05-playlists.jpg" width="160" alt="横屏沉浸播放"/>
</p>
<p align="center">
  <img src="Docs/screenshots/ios/zh-Hans/06-search.jpg" width="160" alt="歌词与标签编辑"/>
  <img src="Docs/screenshots/ios/zh-Hans/07-now-playing.jpg" width="160" alt="设备互传与 iCloud 同步"/>
  <img src="Docs/screenshots/ios/zh-Hans/08-lyrics.jpg" width="160" alt="歌词海报分享"/>
  <img src="Docs/screenshots/ios/zh-Hans/09-sources.jpg" width="160" alt="智能推荐与场景选歌"/>
  <img src="Docs/screenshots/ios/zh-Hans/10-equalizer.jpg" width="160" alt="均衡器与音效"/>
</p>

## iPhone 与 iPad

- **自适应原生界面** — iPhone 使用标签式导航，并为横屏、分屏和折叠外屏提供紧凑布局；iPad 提供分栏资料库、双栏播放页和多窗口，外接键盘支持常用快捷键，按住 ⌘ 显示快捷键一览
- **可定制的播放页** — 在封面、歌词、队列和多种全屏效果（包括「水彩绘本」「水彩小剧场」）之间切换；按钮可自由摆放，封面可选柔光卡片样式，「喜欢」可用心形或五角星，还可以加一颗喜欢与不喜欢合一的按钮
- **完整移动资料库** — 导入“文件”App 中的歌曲、连接远程来源、扫描目录，并在本地、NAS、服务器与云端之间统一搜索、管理歌单和收藏电台
- **后台与系统控制** — 后台音频、锁屏/控制中心、耳机和蓝牙按键；可打开应用内音量，让播放页音量条在系统音量之上再调小；iPhone 上可打开音乐触感，跟着鼓点和低音振动

## macOS 桌面版

Mac 客户端采用原生桌面布局，并与 iPhone、iPad 和 Apple TV 共享资料库、音乐源、歌单与 iCloud 同步数据。

<table>
  <tr>
    <td align="center"><img src="Docs/screenshots/macos/zh-Hans/01-home.jpg" width="420" alt="macOS 资料库"/><br/>桌面资料库与播放</td>
    <td align="center"><img src="Docs/screenshots/macos/zh-Hans/02-sources.jpg" width="420" alt="macOS 音乐源"/><br/>音乐源管理</td>
  </tr>
  <tr>
    <td align="center"><img src="Docs/screenshots/macos/zh-Hans/03-songs.jpg" width="420" alt="macOS 电台"/><br/>电台文件夹与标签</td>
    <td align="center"><img src="Docs/screenshots/macos/zh-Hans/04-now-playing.jpg" width="420" alt="macOS 桌面播放工具"/><br/>小播放器、菜单栏与桌面歌词</td>
  </tr>
  <tr>
    <td align="center"><img src="Docs/screenshots/macos/zh-Hans/05-mini-player.jpg" width="420" alt="macOS 沉浸播放"/><br/>全屏封面、歌词与沉浸画面</td>
    <td align="center"><img src="Docs/screenshots/macos/zh-Hans/06-desktop-lyrics.jpg" width="420" alt="macOS 歌词编辑"/><br/>歌词编辑与逐字打轴</td>
  </tr>
  <tr>
    <td align="center" colspan="2"><img src="Docs/screenshots/macos/zh-Hans/07-menu-bar.jpg" width="860" alt="macOS 设备互传与 iCloud 同步"/><br/>设备互传与 iCloud 同步</td>
  </tr>
</table>

### macOS 专属能力

- **原生桌面界面** — 自定义标题栏、可折叠侧边栏、底部播放栏，以及面向大曲库的原生表格；鼠标侧键、触控板轻扫和 ⌘[ / ⌘] 都能前进后退
- **多选与批量操作** — 歌单、专辑、艺人、风格、搜索和文件夹里的歌可以 ⌘ 点、⇧ 点多选或 ⌘A 全选，右键对选中的歌批量操作
- **迷你播放器与菜单栏播放器** — 在悬浮小窗、菜单栏弹窗和主窗口之间切换，随时查看歌词与队列
- **桌面歌词** — 独立悬浮歌词窗口，支持双行、单行、竖排、锁定和点击穿透
- **快捷键** — 应用内快捷键可自定义；可选的系统级全局快捷键在 Primuse 处于后台时也能控制播放，默认不绑定，不需要辅助功能权限
- **Apple Music / iTunes 资料库导入** — 读取 Mac 上 Music App 中可访问的歌曲和歌单；本地非 DRM 文件可直接播放
- **专业输出控制** — 选择音频输出设备，使用应用内音量，并可切换高保真或音效处理链
- **完整资料库工具** — 智能歌单、重复歌曲清理、标签编辑、歌单导入导出和独立批量刮削窗口；本地文件夹（包括外接盘）会跟随文件变化，外接盘重新连接后自动恢复
- **桌面小组件与多屏显示** — 正在播放、歌词、统计等小组件，以及外接屏大封面和大字歌词
- **DLNA 投送与外观** — 发现局域网播放器并投送；浅色/深色模式、主题色、动态封面取色和多套随系统图标样式变化的应用图标

## Apple TV 版

Apple TV 客户端可以浏览整座曲库、直接连接多种音乐源，并通过 iCloud 或局域网从 iPhone 接收资料库、凭据和播放所需配置。

<table>
  <tr>
    <td align="center"><img src="Docs/screenshots/tv/zh-Hans/01-home.jpg" width="420" alt="Apple TV 首页"/><br/>在电视上听自己的音乐</td>
    <td align="center"><img src="Docs/screenshots/tv/zh-Hans/02-library.jpg" width="420" alt="Apple TV 音乐源"/><br/>音乐源直连与扫码传输</td>
  </tr>
  <tr>
    <td align="center"><img src="Docs/screenshots/tv/zh-Hans/03-playlists.jpg" width="420" alt="Apple TV 电台"/><br/>收藏电台</td>
    <td align="center"><img src="Docs/screenshots/tv/zh-Hans/04-search.jpg" width="420" alt="Apple TV 同步歌词"/><br/>封面与同步歌词</td>
  </tr>
  <tr>
    <td align="center" colspan="2"><img src="Docs/screenshots/tv/zh-Hans/05-now-playing.jpg" width="860" alt="Apple TV 沉浸播放"/><br/>全屏封面与沉浸画面</td>
  </tr>
</table>

### Apple TV 专属能力

- **大屏整库浏览** — 浏览专辑、艺术家、歌曲、歌单和电台，支持全部播放和整库随机播放；艺人页的区块顺序与 iPhone、Mac 共用一份设置
- **遥控器与键盘** — Siri Remote 操作，可选三击遥控器回到上一首，也支持蓝牙键盘快捷键
- **来源直连** — NAS、媒体服务器和网盘由 Apple TV 自己连接，也可以登录 Palveni Connect；存在 iPhone 本机里的音乐和 NFSv4 来源可以经 iPhone 的「Apple TV 中继」在同一 Wi-Fi 下播放
- **扫码传输配置** — Apple TV 展示一次性二维码，iPhone 可在局域网内直接发送资料库快照、音乐源和加密凭据，不要求两台设备使用同一 Apple ID
- **同步歌词** — 读取本地缓存、来源 Sidecar 或服务端歌词，显示逐行/逐字进度与翻译
- **播客、听书与伴唱** — 用遥控器选择单集、继续听书，或在全屏播放页进入伴唱舞台并与 iPhone 麦克风配对
- **顶部展示与多语言** — 在 tvOS 主屏展示最近播放和专辑内容并深层链接回去；界面支持简体中文、繁体中文、英语等 16 种语言

> tvOS 同样具备 FFmpeg 兼容解码，可播放 WMA、DTS、TrueHD 等系统原生解码器不支持的格式。可播放路径取决于来源类型、凭据和中继设置。

## Apple Watch、CarPlay 与系统集成

- **Apple Watch** — 从表上控制 iPhone 的播放、选歌和进度，或把选中的歌曲传到手表离线播放；支持的机型上可用双指互点播放或暂停；表盘复杂功能显示当前播放状态
- **CarPlay** — 浏览最近播放、歌单（按手机上选的排序）、专辑、有声书和播客智能列表；点音频信息可查看音质、选码率、前往专辑或艺人，右上角可显示音质标识或规格，播放页底部按钮可自定义
- **主屏幕小组件** — 正在播放、快速访问、歌词、听歌统计、音乐源、年度回顾，以及按收藏顺序打开专辑、艺人、歌单和有声书的「收藏」小组件
- **控制中心组件** — 在 iOS 控制中心播放/暂停、随机播放、上一首和下一首
- **Siri 与快捷指令** — 播放、随机播放和切歌；有声内容的停顿缩短与语音增强、播客智能列表也能用快捷指令操作
- **Spotlight** — 索引歌曲、专辑和艺术家，从系统搜索直接打开
- **系统播放体验** — 锁屏/控制中心媒体控制（含随机、循环和有声内容倍速）、耳机与蓝牙按键、AirPlay、外接屏和系统媒体键

## 音乐源

| 类别 | 可添加的来源 |
|------|-------------|
| 本地与 Apple Music | iPhone / iPad 文件导入、Mac 本地文件夹和系统音乐资料库、Apple Music 资料库与目录 |
| NAS 与文件协议 | 群晖 DSM、QNAP，以及 SMB/CIFS、WebDAV、FTP/FTPS、SFTP、NFS、S3、UPnP/DLNA |
| 音乐服务器 | Subsonic / OpenSubsonic、Navidrome、Airsonic、Gonic、极空间音乐、飞牛音乐、道理鱼、Songloft、群晖 Audio Station |
| 媒体与有声内容服务器 | Jellyfin、Emby、Plex、Audiobookshelf、Ting Reader |
| 网盘 | 115、123 云盘、百度网盘、阿里云盘、光鸭云盘、Google Drive、OneDrive、Dropbox、Drime、InfiniCLOUD、pCloud |

文件型来源可以只扫描选中的目录，并按目录做增量或完整扫描；音乐服务器可以直接浏览服务端曲库，打开服务器实时搜索后，搜索时会同时查找已添加的服务器，曲库里还没有的歌也能直接播放。使用极空间音乐、飞牛音乐或群晖 Audio Station 时选对应的音乐服务；通过 NAS 的共享文件夹听歌可选 SMB 或 WebDAV。按设备设置来源的启用和同步状态，可以让电视和手机使用不同的曲库。[音乐源与连接手册](https://palveni.com/zh-hans/knowledge/primuse-supported-source-types)

**线路与连接。** 一个来源可以配置内网、公网、厂商通道（群晖 QuickConnect ID、飞牛 FN ID 可直接填写）和其他地址等多条线路，可以命名、自动选路或点一下切换；[Palveni Connect](#远程访问palveni-connect) 是排在最后的一条。经内网地址连媒体服务器前会先核对服务器身份，不是之前那台就不发送登录信息。Navidrome、Subsonic 一类服务器可以添加自定义请求头，用于需要额外请求头才能进入的访问网关。支持的服务器可为移动网络单独选转码音质，转码流边下边播；密码和 OAuth 凭据由钥匙串保存。

**缓存、离线与写回。** 播放缓存按容量设置清理；要留待出门时听，选离线下载，清理播放缓存后仍可播放。离线模式可以全局打开，也可以只给某个来源打开，只播放已下载、已缓存或本机的音频。iCloud 云盘和其他文件提供方里的文件夹可以下载并保持下载。支持写入的文件来源可以把歌词和封面保存到歌曲旁边，群晖和 SFTP 还能改文件名。Apple Music 目录中的曲目由系统播放器播放。[离线下载与缓存](https://palveni.com/zh-hans/knowledge/primuse-offline)

## 播放与格式

- **双解码路径** — 原生高保真引擎负责常见格式，FFmpeg 兼容路径在 iPhone、iPad、Mac 和 Apple TV 上处理系统解码器不支持或不稳定的格式
- **广泛格式支持** — MP3、AAC/M4A、ALAC、FLAC、WAV/AIFF、APE、WavPack、OGG/Opus、WMA、TTA、TAK、Musepack、Shorten、Speex、QOA、DSF/DFF，以及 AC-3、E-AC-3、MLP/TrueHD 等
- **整轨与光盘镜像** — 按 CUE 的曲目边界单独播放各轨，读取曲目标题和 ReplayGain；支持 SACD ISO、DVD-Audio 镜像，以及数据 ISO 里的音频文件
- **DTS 与 DSD** — 支持 `.dts` / DTS-HD 和 WAV 容器中的 DTS-CD；DSD 可选自动、PCM 和 DoP 播放模式
- **无缝与淡入淡出** — 无缝播放、1–12 秒淡入淡出、静音跳过和下一首预热；智能淡入淡出按两首歌的收尾和开头调整衔接，同一张专辑的连续曲目可按原样无缝播放；也可以为两首歌存下固定的过渡（混合点、时长和淡变方式）
- **播放调整** — ReplayGain、变速、变速变调（带减速、夜核等预设，可按半音对齐）、采样率匹配和睡眠定时；A–B 循环反复听同一段，串烧模式连续试听不同歌曲的片段
- **随机与队列** — 随机播放可偏向常听或少听的歌与歌手，并避免同一艺人扎堆、减少近期重复；队列可保持原来的顺序；播放页一键生成相似歌曲电台，支持的服务器使用服务端的相似歌曲接口
- **均衡器与耳机校准** — 手调均衡器、套用 AutoEQ 耳机校准并按输出设备选择预设，也可调节压缩、限幅和混响。[音效与输出手册](https://palveni.com/zh-hans/knowledge/primuse-kb-audio-effects-and-output-zh-hans)
- **音乐视频与多音轨** — 识别同名 MP4/M4V/MOV Sidecar，播放歌曲内嵌的 MV，切换文件内的伴奏等音轨；没有同名音频的视频可作为独立 MV 播放
- **混合来源队列** — 本地、NAS、云盘、服务器和 Apple Music 可出现在同一队列中，由 Primuse 负责跨来源连续切歌

## 歌词与元数据

- **内嵌与 Sidecar** — 读取音频标签、专辑封面、同名/文件夹封面、ID3 SYLT 同步歌词、`.lrc` / `.elrc` / `.lys` / `.yrc` / `.qrc` / `.vtt` / `.srt` / TTML 歌词和同名 MV
- **逐行与逐字歌词** — 标准 LRC、增强逐字时间标记、`offset`、对唱、和声、译文与罗马音，点击跳转、手动浏览后自动跟随，并在 iOS/macOS/tvOS/Watch 多端显示；歌词自带多种语言或多份译文时可逐首切换，译文与音译可分别开关
- **歌词翻译与听歌识词** — 系统翻译或下载离线模型，按语言缓存结果；听歌识词可在本机识别并选择演唱语言，结果可直接按 LRC 编辑
- **歌词编辑与分享** — 逐行或逐字打轴、单字改词、编辑 TTML 原文；时间面板有刻度尺、跟拍校准和按人声自动对齐；可另存为新版本、逐个管理内嵌歌词版本，保存到歌词文件或写入音频标签；选中歌词可生成海报、视频或实况照片
- **刮削** — 内置 iTunes Search、MusicBrainz、LRCLIB 和 AMLL 逐字歌词库；结果页同时查几个来源，先找到的先显示，可逐字段挑选，保存后在后台写入并按封面、歌词、标签分项报告；批量刮削有进度、取消和失败原因
- **标签** — 编辑标签与逐张编辑内嵌封面；音乐源写不进去时修改保存在本机，文件被别处改过时先重读再写、冲突由你选择；本机文件被外部改写后自动刷新
- **自定义来源** — 从文件或网址导入声明式 JSON 规则，为现有歌曲补标签、歌词或封面。[配置示例](#自定义刮削源)

## 播客、有声书与卡拉 OK

- **播客** — 通过 RSS 订阅或用 OPML 迁移，按节目浏览单集、下载后离线收听；智能列表按条件自动收集单集，CarPlay 和快捷指令也能用；有文字稿的单集可以搜索文字并跳到对应时间，生成文字稿时可选本机识别或在线服务，在线转写会在确认后上传音频
- **有声书** — 从文件、Audiobookshelf 或 Ting Reader 添加，书架按作品和章节整理；支持 M4B、跨章节续听、书签、单章循环和睡眠定时（停止后接着听会多退一段，摇一摇延长）；Audiobookshelf 自动读取同名文字稿，也可以一次为各章导入文字稿；Audiobookshelf 与 Ting Reader 的收听进度与服务器同步
- **有声内容音效** — 最高 3 倍速、三档停顿缩短（语速和音调不变）和语音增强，可按节目或按书单独设置；播客片头片尾按规则跳过
- **卡拉 OK** — 在支持的歌曲上调低原唱、只听伴奏、升降调或循环练一句，打开麦克风后可评分和录音；Apple TV 可以用 iPhone 作为麦克风。可选的本机 AI 人声分离需要兼容设备、26.4 或更高版本的系统以及单独下载的模型；由系统播放器接管的 Apple Music 曲目无法进入伴唱模式

## 发现、电台与个性化

- **首页** — 浏览音乐、电台和有声内容；顶部可选封面墙等样式，还有最近添加的歌曲、MV 推荐、场景选歌、听歌排行和最近收听
- **智能推荐** — 可直接自定义选歌方向和推荐场景，推荐的歌可以存为新歌单或加入已有歌单；可选的 AI 服务提供语义搜歌、歌单辅助、歌词翻译和有声内容转写，有文字稿的播客和有声书还能生成可编辑的章节
- **歌曲评论** — 填写自己的评论 API 服务后，可在 iPhone、iPad、Mac 和 Apple TV 的播放页查看歌曲评论；开启「评分与评论」后也能写自己的评论和歌词评论
- **网络电台** — 手动添加、批量导入 M3U/PLS 清单或订阅清单地址，按文件夹、标签和自定义顺序整理；自动发现台标和实时节目信息，支持 SVG 台标和服务端电台同步
- **可编辑布局** — 首页、搜索结果、艺人页和 CarPlay 可调整区块顺序、显示数量与版式，并保存自定义预设
- **个性化外观** — 浅色/深色模式、动态封面取色、主题色、多套自适应 App 图标和统一的界面动效；歌词与文稿可选字体，也可以导入自己的字体文件

## 资料库与同步

- **统一资料库** — 按歌曲、专辑、艺术家、流派、文件夹和来源浏览，支持多碟专辑、评分与评论，以及拼音、歌词全文和组合条件搜索；专辑和艺人按读音字母排序，中日韩名字与英文混排
- **歌单** — 普通或智能歌单，导入导出 M3U8 和 Primuse JSON，也可粘贴支持的平台歌单链接，按歌名和歌手匹配自己的曲库，未匹配的条目可手动补配；Subsonic 歌单可调整顺序并写回服务器
- **队列书签与资料库备份** — 把当前队列存为书签，之后恢复顺序和播放位置；换设备或重建曲库时用资料库备份恢复评分、评论、喜欢的歌曲和自建歌单；评分、评论和红心还可以写进专辑文件夹的 `album.nfo`，重装后扫描读回
- **维护工具** — 重复歌曲检测与逐份试听、只读来源保护、最近删除恢复、标签编辑与来源级重新扫描
- **收听记录与统计** — 最近播放、播放次数、时长趋势和年度回顾；听歌统计把本机记录和服务器的统计合在一起，同一次收听只算一次
- **Scrobble** — Last.fm 和 ListenBrainz（可填写自建的兼容服务器），失败记录可重试
- **CloudKit 同步** — 分别同步歌单、智能歌单、音乐源、云盘账号、刮削器设置、播放历史、统计和偏好设置
- **局域网互传与网页管理** — 在附近设备之间发送选中的歌曲或离线缓存，也可通过浏览器管理传输文件
- **家庭共享** — 通过 CloudKit 分享普通歌单、智能歌单和家庭音乐源；个人收藏保持私有
- **Apple Music** — 同步资料库和歌单、用系统选歌器添加歌曲并搜索 Apple Music 目录；显示无损、高解析度无损与杜比全景声等实际音质，换区时自动匹配当前商店目录

## 交流反馈

欢迎微信扫码加入 **Palveni** 群聊，交流使用体验、反馈问题与建议。点击图片可查看最新群二维码。

<p align="center">
  <a href="https://palveni.com/api/public/community/wechat-qr">
    <img src="https://palveni.com/api/public/community/wechat-qr?v=28f65e15e6c97d1cee1ef85169e972a0d363d7902b466de66ddf2f6042584579" width="320" alt="Palveni 微信群聊二维码"/>
  </a>
</p>

[Primuse 图标征集与投票](https://palveni.com/zh-hans/funbox/primuse-icon-vote)

## 从源码构建

以下步骤用于在 Mac 上从源码构建。安装正式版可使用页首 App Store 入口。

### 环境要求

| 组件 | 系统或工具版本 |
|------|----------|
| 开发工具 | macOS 上的 Xcode，工程使用 Swift 6。1.13.1（137）归档使用 Xcode 27.2 |
| iPhone / iPad | iOS / iPadOS 18.0+ |
| Mac App | macOS 15.0+，Apple 芯片 |
| Apple TV | tvOS 17.0+ |
| Apple Watch | watchOS 10.0+ |

### 1. 克隆并打开项目

```bash
git clone git@github.com:chenqi92/primuse.git
cd primuse
open Primuse.xcodeproj
```

首次打开时，Xcode 会解析 Swift Package Manager 依赖，其中 Palveni Connect 包会下载对应版本附带的 XCFramework。FFmpeg 的 XCFramework 已随仓库提供。

### 2. 配置签名

1. 在 Xcode 中选择 **Primuse** 项目。
2. 为需要构建的 App 与扩展 Target 设置自己的 Apple Developer Team。
3. iOS 主 App、Widget、Activity、Watch App、Watch Widgets、macOS、tvOS 与 Top Shelf 使用不同的 Bundle/Entitlement 组合，建议保持 Xcode 的自动签名。
4. 真机使用 DLNA Renderer 时，需要在 Apple Developer 后台为 App ID 开启 Multicast Networking，并确保描述文件包含 `com.apple.developer.networking.multicast`。

工程文件由 XcodeGen 2.46.0 根据 `project.yml` 生成，不要手改 `Primuse.xcodeproj`；可以修改 `project.yml` 中的 `DEVELOPMENT_TEAM` 后重新生成（`xcodegen generate --spec project.yml`）。

### 3. 配置本地密钥（可选）

```bash
cp Config/Secrets.local.xcconfig.example Config/Secrets.local.xcconfig
```

按需填入云盘 OAuth 和 Last.fm 配置。`Config/Secrets.local.xcconfig` 已被 Git 忽略；未配置某项内置 OAuth 凭据时，对应服务可能需要开发者自己的客户端配置。

### 4. 构建与测试

```bash
# 通用 iOS 模拟器构建
xcodebuild -project Primuse.xcodeproj \
  -scheme Primuse \
  -destination 'generic/platform=iOS Simulator' \
  build

# Apple TV 模拟器构建（Palveni Connect 的 tvOS 模拟器版本只有 arm64，需要 Apple 芯片的 Mac）
xcodebuild -project Primuse.xcodeproj \
  -scheme PrimuseTV \
  -destination 'generic/platform=tvOS Simulator' \
  build

# PrimuseKit 测试
swift test --package-path PrimuseKit
```

### 5. 开发工具与提交检查

```bash
# 交互式选择构建、安装和启动操作
scripts/primuse-dev.sh

# 查看可用的 iPhone / iPad，覆盖安装并保留 App 数据
scripts/primuse-dev.sh devices
scripts/primuse-dev.sh ios-overwrite

# 安装到 iOS 模拟器或 Apple TV，构建并启动 Mac App
scripts/primuse-dev.sh sim
scripts/primuse-dev.sh tv
scripts/primuse-dev.sh mac
```

真机构建前可运行 `scripts/check-apple-signing.sh`，提前检查证书私钥和 `codesign` 权限。

提交前运行架构关卡 `python3 -I scripts/gate/gate.py`，用 `sh scripts/install-git-hooks.sh` 装上提交与推送钩子。规则与理由见 [AGENTS.md](AGENTS.md) 和 [Docs/ARCHITECTURE.md](Docs/ARCHITECTURE.md)。

## 自定义刮削源

刮削源为曲库中已有的歌曲查找标签、歌词、静态或动态封面。在设置中打开「导入刮削源」，选择 UTF-8 JSON 文件，或粘贴 JSON / HTTPS 配置地址。导入前可以查看请求域名、方法和所需权限。通过网址导入时可选择是否自动更新。更新扩大能力或变更请求来源时，需要重新确认。

下面的示例适用于返回 `results` 数组的元数据服务。把示例域名换成自己的服务地址，按实际响应设置字段路径。

```json
{
  "id": "my-catalog",
  "name": "My Catalog",
  "version": 1,
  "capabilities": ["metadata"],
  "search": {
    "url": "https://catalog.example.org/search",
    "method": "GET",
    "params": { "q": "{{query}}", "limit": "{{limit}}" },
    "rule": {
      "format": "json",
      "path": "results",
      "array": true,
      "fields": {
        "id": { "path": "track_id" },
        "title": { "path": "name" },
        "artist": { "path": "artist" }
      }
    }
  }
}
```

`{{query}}` 和 `{{limit}}` 由播放器填入。`rule.path` 选择结果数组，`fields` 把每条记录的字段映射成 Primuse 使用的 `id`、`title` 和 `artist`。导入器使用声明式规则。旧配置中可识别的规则可迁移，其余 JavaScript 解析逻辑需要改写。[规则定义](PrimuseKit/Sources/PrimuseKit/Metadata/Scraping/ScraperJSONRule.swift)

## 项目结构

```text
primuse/
├── Primuse/                        # iOS、iPadOS 与 macOS 共用的主应用代码
│   ├── App/                        # App 入口、依赖装配、CarPlay、外接屏与键盘命令
│   ├── Services/
│   │   ├── AI/                     # 可选智能服务、语义搜索与音频转写
│   │   ├── AppleMusic/             # MusicKit 目录、资料库与混合队列
│   │   ├── Audio/                  # 播放引擎、原生/FFmpeg 解码、缓存与音效
│   │   ├── Cloud/                  # CloudKit、家庭共享、跨端快照和凭据同步
│   │   ├── Comments/               # 自填评论服务
│   │   ├── DLNA/                   # UPnP/AV Renderer 与投送
│   │   ├── Library/                # 曲库、扫描、Spotlight 与维护工具
│   │   ├── Lyrics/                 # 歌词翻译、桌面歌词与时间对齐
│   │   ├── Metadata/               # 标签、Sidecar 与刮削器
│   │   ├── PalveniConnect/         # 远程访问：账号、隧道端点与线路
│   │   ├── Playlist/               # 歌单导入、匹配与服务器同步
│   │   ├── Podcast/                # 播客订阅、单集与离线下载
│   │   ├── Radio/                  # 网络电台、清单订阅、台标与实时元数据
│   │   ├── Relay/                  # iPhone 到 Apple TV 的局域网中继
│   │   ├── Scrobble/               # Last.fm 与 ListenBrainz
│   │   ├── Sources/                # NAS、协议、服务器和云盘连接器
│   │   ├── Transfer/               # 局域网设备互传与网页文件管理
│   │   └── Watch/                  # WatchConnectivity 桥接
│   ├── Views/                      # iOS 与 macOS 界面
│   └── Resources/                  # 16 种本地化、资源和隐私清单
├── PrimuseKit/                     # 跨平台共享的模型、策略、曲库目录与流解析
│   ├── Sources/PrimuseKit/         # 按领域分子目录：Audio、Catalog、Lyrics、Sources、Streaming 等
│   └── Tests/PrimuseKitTests/      # 与源目录一一对应
├── PrimuseTV/                      # Apple TV App
├── PrimuseTopShelf/                # tvOS Top Shelf 扩展
├── PrimuseWatch/                   # Apple Watch App
├── PrimuseWatchShared/             # Watch App 与复杂功能共享模型
├── PrimuseWatchWidgets/            # Watch 表盘复杂功能
├── PrimuseWidgetExtension/         # iOS/macOS 小组件与控制中心组件
├── PrimuseKaraokeModelDownloader/  # 系统按需下载的模型资源扩展
├── PrimuseTests/ PrimuseMacTests/ PrimuseTVTests/ CarPlayEditorUITests/
├── ShareRelay/                     # 歌曲分享链接的可自部署中继服务
├── Frameworks/FFmpeg/              # iOS/macOS/tvOS FFmpeg XCFramework
├── Vendor/SMBKit/                  # 内置纯 Swift 6 SMB 客户端
├── Vendor/LibNFS/                  # 随仓库的 libnfs 源码
├── Config/                         # Entitlements、xcconfig 与 Info 配置
├── scripts/                        # 构建、安装、签名、FFmpeg、截图工具与架构关卡（gate/）
└── project.yml                     # XcodeGen 工程定义与统一版本号
```

## 依赖包

| 包或框架 | 用途 |
|----------|------|
| [SFBAudioEngine](https://github.com/sbooth/SFBAudioEngine) | 高保真音频解码与 DSD 支持 |
| FFmpeg 8.1（仓库内动态 XCFramework） | DTS/DTS-CD、多声道降混和兼容格式解码 |
| [GRDB.swift](https://github.com/groue/GRDB.swift) | SQLite 资料库持久化 |
| [Palveni Connect](https://github.com/chenqi92/palveni-connect) 0.2.10 | 远程访问隧道（iOS、macOS、tvOS） |
| [Citadel](https://github.com/orlandos-nl/Citadel) | SSH/SFTP 客户端 |
| [libnfs](https://github.com/sahlberg/libnfs) 8.0.0（源码随仓库，`Vendor/LibNFS`） | NFS 客户端 |
| [swift-crypto](https://github.com/apple/swift-crypto) | 加密与签名操作 |
| [swift-nio](https://github.com/apple/swift-nio) | 异步网络基础设施 |
| [SwiftDraw](https://github.com/swhitty/SwiftDraw) | SVG 电台台标与矢量图像渲染 |

SMB 2.0.2–3.1.1（`Vendor/SMBKit`）、FTP/FTPS 与 WebDAV 客户端为项目内置实现，不依赖第三方包。

系统框架包括 MusicKit、CloudKit、AVFoundation、MediaPlayer、CarPlay、WidgetKit、WatchConnectivity、App Intents、Core Spotlight、Translation 和 Network.framework。

## 架构

### 音频管线

```text
本地 / NAS / 协议 / 媒体服务器 / 云盘
  → SourceManager / StreamResolver / Range Fetcher
  → CUE Segment 与缓存/预热策略
  → NativeAudioDecoder（SFBAudioEngine）或 FFmpegAudioDecoder
  → AVAudioConverter
  → AVAudioEngine（Player → Mixer → EQ / Dynamics / Reverb → Output）

Apple Music
  → MusicKit ApplicationMusicPlayer
  → Primuse 混合队列与系统 Now Playing 状态协调
```

### 曲库、元数据与歌词

```text
扫描来源
  → 文件标签 + Sidecar + CUE 展开
  → MetadataBackfillService
  → 曲库目录 LibraryCatalog（SQLite，曲库的唯一数据源，内存里只保留有界窗口）
  → MetadataAssetStore（封面与歌词）

手动 / 自动 / 批量刮削
  → ScraperManager
  → 内置刮削器或声明式 JSON 数据源
  → 标题/艺术家/专辑/时长候选排序
  → 本地缓存，或 SidecarWriteService 写回受支持来源
```

### 连接线路

```text
音乐源线路（按顺序尝试）
  内网地址 → 公网地址或厂商通道 → 其他地址 → Palveni Connect

Palveni Connect 线路
  → PalveniConnectEndpointPool：每个「节点 + 服务」一个本机回环端口
  → 原有连接器照常连接 127.0.0.1:端口（HTTPS 按服务自己的主机名校验）
  → QUIC 隧道（直连优先，必要时经中转）→ 家庭节点 → 家里的服务
```

### 跨设备数据

```text
iPhone / iPad / Mac
  ↔ CloudKit：歌单、来源、设置、历史、统计、资料库快照
  ↔ iCloud Keychain / 加密凭据包
  ↔ Apple TV：CloudKit 同步或局域网二维码直传
  ↔ Apple Watch：WatchConnectivity 播放控制与离线文件传输
```

### CI/CD

当 `project.yml` 中的版本号或构建号变化，或手动触发发布工作流时，GitHub Actions 整理中英文更新日志，并可创建或更新 GitHub Release。[发布工作流](.github/workflows/release.yml)

## 说明

Primuse 不提供音乐内容或云存储。你需要使用自己的文件、服务器和第三方账号；各服务的可用性取决于提供商、地区、账号权限和 API 状态。请遵守内容来源的服务条款和适用法律。

## 许可证

Copyright (c) 2026 Welape

除另有许可声明的部分外，Primuse 采用 **GNU Affero General Public License 第 3 版，仅限该版本（`AGPL-3.0-only`）**，完整条款见 [LICENSE](LICENSE)。本软件不提供任何担保，包括适销性或特定用途适用性的默示担保。

第三方依赖及带有独立许可声明的资源继续遵循各自的许可证。此前按 MIT 发布的代码保留其原有授权；以下历史声明不为后续新增或修改的代码提供 MIT 授权。

<details>
<summary>历史 MIT 版权与许可声明</summary>

```text
MIT License

Copyright (c) 2026 Welape

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
SOFTWARE.
```

</details>
