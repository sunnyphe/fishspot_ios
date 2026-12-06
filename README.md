# 小包钓点 iOS

「小包钓点」的 iOS 客户端。UI、配色、交互对齐手机版网页（`webapp/static`），
数据直接走线上接口 `https://fishspot.pheapp.com`。

- 版本：**v1.7.0**（`MARKETING_VERSION = 1.7.0`）
- 最低系统：iOS 16.0
- 依赖：无第三方库（纯 SwiftUI + MapKit + AVKit）
- 构建方式：GitHub Actions 在 macOS 运行器上 `xcodebuild`，**显式关闭签名**
  （`CODE_SIGNING_ALLOWED=NO`），产出未签名 IPA

## 目录

```
Fishspot/
├─ App/            入口与根视图
├─ Core/           主题 token、模型、网络、登录态、图片缓存、地名、本机压缩版缓存、定位、上传队列（分片 + 断点续传）
├─ Features/
│  ├─ Login/       登录页 + 滑块人机验证
│  ├─ Album/       顶栏、相册（网格/列表、搜索、筛选）
│  ├─ Detail/      相册详情（大图/视频、星标、改名、删除）
│  ├─ Map/         地图全览（MapKit）
│  ├─ Upload/      选素材入队、逐条进度、断点续传
│  └─ Profile/     账号、用户协议、隐私政策
└─ Resources/      AppIcon、品牌图、协议 HTML
project.yml        XcodeGen 工程描述（生成 Fishspot.xcodeproj）
.github/workflows/ios-unsigned.yml
```

## 构建

CI 每次 push 到 `main` 或打 `v*` tag 都会构建：

1. `xcodegen generate` 生成工程；
2. `xcodebuild archive`，参数带 `CODE_SIGNING_ALLOWED=NO`、`CODE_SIGNING_REQUIRED=NO`、
   `CODE_SIGN_IDENTITY=""`；
3. 校验产物确实没有签名（`codesign -dv` 不含 `Authority=Apple`）；
4. 打包成 `Payload/Fishspot.app` → `Fishspot-iOS-v1.7.0-unsigned.ipa`；
5. 上传为 Actions artifact（保留 90 天）；打 tag 时同时挂到 Release。

本地构建（需要 macOS + Xcode 15 以上）：

```bash
brew install xcodegen
xcodegen generate
xcodebuild -project Fishspot.xcodeproj -scheme Fishspot \
  -configuration Release -sdk iphoneos -destination 'generic/platform=iOS' \
  -archivePath build/Fishspot.xcarchive archive \
  CODE_SIGNING_ALLOWED=NO CODE_SIGNING_REQUIRED=NO CODE_SIGN_IDENTITY=""
```

## 安装未签名 IPA

未签名包不能直接装到非越狱设备，需要自签工具注入自己的证书：

- **AltStore / SideStore**：把 IPA 拖进 AltStore，用 Apple ID 自签（免费账号 7 天有效）；
- **Sideloadly**：Windows/macOS 均可，连数据线自签安装；
- **Xcode**：打开本仓库工程，把 Signing Team 换成自己的，直接 Run 到真机。

下载地址：Actions 里最新一次 `Build unsigned IPA` 的 artifact，或
[Releases](https://github.com/sunnyphe/fishspot_ios/releases) 中对应版本的 IPA。

## 与网页版的功能对照

| 模块 | 网页（手机版） | iOS |
| --- | --- | --- |
| 登录 | 手机号 + 密码 + 滑块 | 一致（滑块容差由服务端下发） |
| 短信登录 / 注册 / 找回密码 | 支持 | 一致（60 秒倒计时、发码即作废滑块票据、首次登录强制改密） |
| 相册 | 网格/列表、搜索、鱼种筛选、星标、三档排序 | 一致 |
| 相册卡片「地图」按钮 | 手机端已移除，桌面端保留 | 不显示（与手机端一致） |
| 详情 | 封面展开/收起动画、左右切换、索引、缩略图条 | 一致 |
| 详情编辑 | 钓点改名/鱼种/备注、素材改名/星标/删除/备注、拍摄时间 | 一致 |
| 导航 | 高德 / 百度 / 苹果三选 | 高德 / 苹果二选（`iosamap://` 优先，未装则走高德 H5） |
| 微调坐标 | 拖大头针改素材坐标，超阈值拆新钓点 | 一致（MKMapView 拖拽 + 实时距离 + 拆分提示） |
| 地图 | 天地图底图、侧栏钓点列表、搜索、只看星标 | MapKit（标准/卫星）、底部钓点列表、搜索、只看星标、标注显示条数 |
| 建钓点 | 上传时服务端读 EXIF，按 500 米归并或新建 | App 导入素材时就按**同一套规则**在本地建点/归并，立刻可见，之后上传只是往上挂素材 |
| 上传 | 分片上传、断点续传、多并发、查重 | 一致：4MB 分片 + 断点续传（退出 App 也不丢任务）+ 查重与失败原因；串行不并发 |
| 同步 | 保存即写服务器变更日志；定时拉取变更刷新 | 本地优先 + 增量双向同步（UUID 主键、软删除、outbox 上行、游标下行） |
| 修改密码 | 支持（需验旧密码） | 一致 |
| 后台管理 | 完整（7 个 tab） | 未实现（管理操作请在网页端） |
| 协议 | 弹层 | 原生 sheet，正文与网页同源打包 |

> **底图差异**：网页用天地图（个人 key，日配额约 1 万次、非商用），iOS 用系统 MapKit
> （中国大陆底图与 POI 由高德提供）。两者坐标系都是 GCJ-02 体系，钓点位置一致，
> 但路网细节与注记风格会不同；卫星图在 iOS 上是 MapKit 自带的 `hybrid`，不额外收费。

## 上传与断点续传

上传不是「点一下传一批」的一次性动作，而是一条条**持久化任务**：

1. 选完素材先复制到沙盒 `Application Support/FishspotUploadQueue/`，任务清单写
   `tasks-<accountId>.json`（素材不进 iCloud 备份）；
2. 逐条向服务端开上传会话，按 4MB 切片 PUT；每收到一个分片就把序号写回清单；
3. 关掉上传页、切到地图页、退到后台、甚至划掉 App，任务都还在；
   下次启动登录态恢复后自动续传，只补服务端缺的分片，不会从头再传 200MB 视频；
4. 网络抖动按 1.7 倍指数退避重试（最多 6 次），之后停在「待续传」，
   回到前台或点「继续上传」继续；服务端会话 7 天后过期则自动重新开局；
5. 上传完成 / 重复跳过会删掉本地副本，清单保留 7 天可查，顶栏上传按钮上的数字是未完成数量。

## 本地建点与本地预览（v1.5.0 / v1.6.0）

导入素材的那一刻就把钓点建好、把素材显示出来，而不是等整段文件传完：

1. 素材落沙盒队列后，用 ImageIO 读照片 EXIF / 用 AVAsset 读视频的 QuickTime 定位；
2. 在本地已有的钓点里找 **500 米内最近的一个**（半径来自 `GET /api/sync/rules`，
   距离用与服务端完全相同的 haversine，取整到米），命中就归入；
3. 没命中就本地新建，名字直接是 **地名（区 + 街道）**：先查本地地名缓存
   （约 110 米网格，同一片水域导过就秒回、断网也有），再问 `GET /api/geo/reverse`。
   该接口与服务端入库时共用 `region_base_name()`，所以两端拼出来的名字一致，
   不会出现「临安区玲珑街道」和「玲珑街道」两种写法；重名按 `XX · 2` 递增；
4. 地名一时拿不到（断网 / 逆地理超时）才退回 `YYYY-MM-DD 钓点`，等服务恢复后
   自动改成地名；老版本留下的日期兜底名也会在启动时按同样规则补改（每次最多 20 个）；
5. 新钓点与其中的素材立刻出现在相册里（`spot.uuid` 已在本地生成），同时进 outbox 上行；
6. 素材详情立刻可用：照片读本机 1600px 压缩版，视频优先播本机 720p（还没上传完就播
   队列里的原片）；相册封面、缩略条、视频占位都走同一份本机文件，不依赖上传与签名；
7. 上传前先确认这个钓点已经在服务端（`ensureSpotSynced`），拿到服务端确认后
   才发 `init`，并把 `spotUuid` + `mediaUuid` 一起带上——服务端沿用这两个 uuid，
   于是两端从第一条素材起就是同一条记录，不会出现「服务端按坐标又建了一个点」。

两端的规则参数只有一处来源：客户端不写死半径，`/api/sync/rules` 取不到才回落默认 500；
地名只有一处拼法：`/api/geo/reverse` 的 `name` 字段。

## 本机只存压缩版，原图按需（v1.7.0）

手机空间有限，本地只保留「能看能播」的压缩版，原图/原片始终只有服务器一份：

| 类型 | 本地存什么 | 用来做什么 |
| --- | --- | --- |
| 照片 | `<uuid>.jpg`，长边 1600px（`LocalPreview`） | 相册封面、缩略条、详情页展示 |
| 视频 | `v-<uuid>.mp4`，720p H.264（服务端 `play_key`） | 详情页播放，纯磁盘读、点开即播 |
| 原图 / 原片 | **不落盘** | 用户点「原图」时才按需取（照片走 URLSession，视频走 AVPlayer 流式） |

- 导入时素材本来就在队列里，照片顺手压成 1600px；视频先播队列原片（本地文件，零等待），
  上传完成删掉原片后，进详情页时把服务端转码好的 720p 拉到本地（`prefetchVideos`，
  串行、低优先级、跳过正在看的那条），之后再打开就是本地文件播。
- 缓存目录整体上限 512MB，超了按「最久没用」淘汰，不会把用户相册塞满。
- 播放器不再先 `await load(.isPlayable)` 再建：那一步在远端 URL 上要拉 moov、握手，
  往往一两秒，界面就一直停在「视频加载中…」。现在直接 `AVPlayer(url:)` + `play()`，
  封面压在上面，`timeControlStatus == .playing` 时淡出；TabView 里非当前页不建播放器，
  免得三四个 AVPlayer 抢解码器。
- 详情页左下角是「原图」：本地是压缩版时出现，点它才去服务器取原片；已经在看原图时
  按约定不再给按钮，只留一个「原图」标记（换一张素材自动回到压缩版）。

## 双向同步（v1.4.0）

- **主键**：钓点与素材在服务端都有全局 UUID（`uuid`），跨端只认它，名称/坐标不参与匹配。
- **本地优先**：读写都先落本地（`Application Support/FishspotSync/entities-<账号>.json`），
  断网也能翻相册、改备注、加星标；改动立刻在界面生效，同时进 `outbox-<账号>.json` 待同步队列。
- **上行**：联网后按顺序 `POST /api/sync/push`，服务端校验、写 `oplog`，返回最终版本；
  客户端直接用返回值覆盖本地（这就是「最后修改胜出」的落地）。
- **下行**：`GET /api/sync/pull?cursor=N` 只拉游标之后的变更；游标为 0 时走
  `GET /api/sync/bootstrap` 拿一次快照，避免把历史流水全跑一遍。
- **删除**：全链路软删除（`is_deleted` / `deleted_at`），展示层过滤；任意一端删了，
  另一端后续的普通修改一律被拒（服务端返回「已删除」），最终两端都是删除状态。
- **失败**：网络中断保留 `pending` 自动重试；服务端拒绝的标记为冲突并保留原因，不自动覆盖用户数据。

## 接口依赖

| 接口 | 用途 |
| --- | --- |
| `GET /api/auth/challenge`、`POST /api/auth/captcha/check` | 滑块 |
| `POST /api/auth/login` | 登录（返回 token、mediaToken） |
| `GET /api/me` | 启动时恢复登录态 |
| `GET /api/spots`、`GET /api/spots/{id}` | 相册与详情 |
| `PATCH /api/spots/{id}`、`DELETE /api/spots/{id}` | 星标、改名、鱼种、备注、删除相册 |
| `PATCH /api/media/{id}`、`DELETE /api/media/{id}` | 素材改名、星标、鱼种、备注、微调坐标、删除 |
| `GET /api/geo/reverse` | 逆地理 → 钓点地名（区+街道）与完整地址 |
| `GET /api/sync/rules` | 建点规则（归并半径、兜底名模板、名称长度） |
| `GET /api/species/suggestions` | 鱼种候选（最近使用 + 常见鱼种） |
| `POST /api/me/password` | 修改密码（返回新 token） |
| `POST /api/auth/sms/send`、`/api/auth/login-sms`、`/api/auth/register`、`/api/auth/reset-by-sms` | 短信登录、注册、找回密码 |
| `GET /api/sync/bootstrap`、`GET /api/sync/pull`、`POST /api/sync/push`、`GET /api/sync/head` | 增量双向同步（游标 + oplog） |
| `POST /api/upload/resumable/init` | 打开上传会话，返回 uploadId / 分片大小 / 已收分片 |
| `GET /api/upload/resumable/{id}` | 查会话进度（uploading / processing / completed） |
| `PUT /api/upload/resumable/{id}/chunk/{i}` | PUT 单个 4MB 分片（幂等，可重发） |
| `POST /api/upload/resumable/{id}/complete` | 合并分片、抽 EXIF/GPS、入库 |
| `GET /uploads/{key}?t=<mediaToken>` | 图片/视频（必须带签名） |

## 版本记录

| 版本 | 日期 | 说明 |
| --- | --- | --- |
| v1.7.0 | 2026-12-07 | 本机只存压缩版 + 原图按需：照片 1600px、视频服务端 720p 下到本地，详情页点开即播（不再等 `load(.isPlayable)`、非当前页不建播放器、进页面即预取同相册视频）；左下角新增「原图」按需取原片，已在看原图时不再给按钮；相册封面去掉「待传 N」；鱼种名去掉一切标点（含全角半角括号与引号，服务端 `split_species` 同一套规则）；鱼种/备注未填写时不再显示「未填写」；详情页去掉名称下的小字与左右箭头；地图右下角加定位按钮（只在点击时请求权限） |
| v1.6.2 | 2026-12-07 | 快照结构版本（schema=2）：升级后旧快照缺 `storageKey`，载入时把游标归零、下次联网整份重拉，之前已经传完的视频立刻恢复可播；其余同 v1.6.1 |
| v1.6.1 | 2026-12-07 | 五个修复：①刚传完的视频播不了——转码后的 `play_key` 由后台线程补写、不产生 oplog，客户端永远拿不到，现在转码完成即记一条变更，且视频在转码前退到原片直接播；②首图偏移/被裁——详情页首图那份 `matchedGeometryEffect` 会把相册卡片的尺寸粘过来，已去掉；③鱼种不再带标点——输入按「、，；/」等拆成独立名字，展示用空格分隔，老数据自动拆干净；④素材卡片不再显示上传状态（进度只在「上传」页看）；⑤「全部 / 星标 / 缩略图-列表」点了没反应甚至误开相册——头部与网格同处一个 ScrollView 时命中区错位，现拆成固定头部 + 独立滚动区 |
| v1.6.0 | 2026-12-07 | 导入即出名 + 导入即可看：相册名直接取地名（区+街道），与 `/api/geo/reverse`（服务端同一套 `region_base_name`）一致，本地按 110 米网格缓存、断网退日期兜底并自动补改；详情页与相册封面改用本机原片/首帧，照片秒看、视频秒播，不再等上传完成；上传中素材在详情页显示进度并暂时收起改名/星标/删除 |
| v1.5.0 | 2026-12-06 | 建钓点搬到 App 本地：导入照片/视频时读内嵌 GPS，按服务端同一套规则（`/api/sync/rules` 下发的 500 米半径 + 同样的 haversine + 同样的重名序号）就地建点或归并，离线也成立、导入即可见；上传时把 `spotUuid`/`mediaUuid` 一并交给服务端沿用，不再由服务端另建；相册卡片显示「待传 N」，空相册也有可编辑的空态 |
| v1.4.0 | 2026-12-06 | 启动页改成只显示图标并做呼吸动画；接入双向增量同步：钓点/素材都有全局 UUID，本地优先读写（离线可用），人工操作先落本地再进 outbox 上行，用游标拉服务端增量；删除统一软删除、冲突按「删除优先 → 最后修改胜出」自动消解 |
| v1.3.0 | 2026-12-05 | 上传改「任务制 + 断点续传」：选中的素材复制进沙盒队列并写清单，4MB 分片经 `/api/upload/resumable/*` 上传；关弹窗/退后台/杀掉 App 都不丢任务，重新进入自动按服务端 `received` 只补差集续传；上传失败按指数退避重试，连续失败停在「待续传」可手动继续；顶栏显示未完成数量；选择素材改为文件级导入，不再把整段视频读进内存 |
| v1.2.0 | 2026-12-05 | 对齐手机版网页：相册三档排序与 ★N 标记；详情页补齐钓点/素材的鱼种、备注、改名、素材星标与删除、拍摄时间、左右翻页与索引、导航（高德/苹果）、在地图中查看、微调坐标；地图页加钓点列表（搜索+只看星标）与标注条数；上传改逐条进度与结果；账号页加修改密码 |
| v1.1.1 | 2026-12-05 | 修复详情页图片/视频全部打不开：素材 key 是裸文件名，旧代码漏了 `/uploads/` 前缀与 `t=` 签名（封面自带前缀所以只有详情页挂）；空字符串 key 不再穿透；mediaToken 过期自动续签；视频加封面占位与失败重试；地图支持标准/卫星切换 |
| v1.1.0 | 2026-12-05 | 滑块改为固定手势层 + 绝对坐标（修跟随抖动/滞后）；登录页补齐验证码登录、注册、找回密码；登录按钮点击总有反馈；新增首次登录强制改密 |
| v1.0.2 | 2026-12-05 | 登录失败后滑块自动回到起点并换图（服务端票据一次性，旧版会停在「已通过」的假状态） |
| v1.0.1 | 2026-12-05 | 修复真机滑块「加载失败」：失败可点击重试、自动重试、错误原因可见；轨道与图片铺满方式对齐网页（缺口不再错位） |
| v1.0.0 | 2026-12-05 | 首个版本：登录、相册、详情、地图、上传、协议 |
