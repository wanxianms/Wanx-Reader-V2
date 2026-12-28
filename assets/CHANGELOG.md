## 2.2.9
- 界面逐页按苹果设计规范清理：书架、找书与发现、书籍详情、下载中心、阅读器外围、设置、引导页等全部页面与弹窗、菜单、提示条的字号统一到规范阶梯，最小字号不低于 11
- 全软件间距、圆角、图标尺寸统一为规范数值，按钮与图标触控区不小于 48
- 浅色与深色模式下次要文字、状态色对比度达到 4.5:1 以上，状态不再只靠颜色区分
- 图标按钮补齐无障碍标签与提示，系统大字号下各页面布局不溢出
- 空状态、加载与错误提示的文案和呈现统一，权限弹窗补取消出口

## 2.2.8
- 界面按苹果设计规范重构：全软件字号改为统一阶梯，正文与说明文字更大更易读，最小字号不低于 11
- 浅色与深色模式的次要文字、提示文字对比度提升到 4.5:1 以上，深色模式下不再发灰看不清
- 搜索框改为浅色填充圆角样式，分段控件、列表、按钮、标签的圆角与间距统一
- 底部导航液态玻璃按规范校准：玻璃只用于底部导航层，填充与描边更通透，选中状态更清楚，5 秒自动下缩行为不变
- 系统大字号下空状态与提示页布局不再溢出，图标按钮保留无障碍标签

## 2.2.7
- 书源管理新增多选：可全选书源批量开启、关闭或删除，长按书源也可进入多选
- 人机验证改为系统检测到需要验证时直接弹出验证窗口完成验证，验证后自动重试，不再在书源列表里提供验证入口

## 2.2.6
- 下载只能下前十章、后面全部失败已修复：锁定章节改为在已登录的浏览器环境里调用官网全文接口获取整章，并发下载不再互相清掉登录状态；账号无网页阅读权益时失败提示会说明原因
- 书籍详情页新增「刷新登录状态」按钮：登录后点刷新会按最新登录状态重新加载详情与目录，并清除登录前缓存的未登录片段章节，重新下载或预读不再拿到旧缓存内容

## 2.2.5
- 书源触发验证码/人机验证时弹窗提供「手动验证」入口，打开内置浏览器手动完成验证，验证状态按书源保存并自动重试；书源管理菜单也可随时手动验证

## 2.2.4
- 登录后重新下载不再拿到旧的未登录片段：之前未登录时缓存的片段章节会作废重抓，仍被锁定的章节按需要登录报错、不再当成功缓存
- 下载中心「孤儿文件」改名为「无用缓存」，说法更直白

## 2.2.3
- 登录后下载正文不再是未登录片段：登录页面与正文请求使用一致的浏览器标识，登录同步不再覆盖已保存的会话，子域名收集的登录状态也能用于正文请求，章节仍被判锁定时自动用浏览器方式重试

## 2.2.2
- 未下载的小说支持在线预阅读前十章，在书籍详情目录点击章节即可开始，读完可直接下载全本继续读
- 书源登录状态重启软件后不再丢失，登录 Cookie 与登录信息都会持久保存并在启动时恢复

## 2.2.1
- 封面下载改用图片请求方式，不再被图片服务器拒绝；已下载没封面的书会自动重新补上封面

## 2.2.0
- 下载的 EPUB 封面保存到本地并在书架显示，已入库没封面的书会自动从书里补上封面
- 下载页同一任务不再重复显示，全部与进行中各显示一次，计数与卡片一致

## 2.1.9
- 书源登录彻底按源隔离，只在一个书源登录不会让其他书源提示已登录，未检测到新登录状态不再误报已保存
- 书籍详情名字、作者与简介布局不再溢出，统计三项完整显示
- 下载已完成筛选正常显示，同一本书不再重复出现

## 2.1.8
- 发现页占位地址分类不再被 404 拦下，JS 列表规则可正常请求真实接口
- 脚本需要浏览器解析能力时自动切换引擎，不再报未定义错误
- 反爬探针页识别为验证页并走浏览器兜底，不再显示空列表
- 下载页同一本书不再重复出现，筛选计数与列表一致
- 底栏五秒后自动下缩隐藏
- 发现页加载下一页不再被底栏挡住
- 书籍详情整页可滑动

## 2.1.7
- 底栏 5 秒无触摸自动下缩，触摸任意处恢复，不再挡住页面底部按钮
- 发现页列表加底部留白，加载下一页不再被底栏挡住
- 书籍详情整页可滑动，目录不再只能滑最下面一小块
- 修复下载中心加载失败
- 底栏液态玻璃效果
- 书源登录按源隔离，不再跨站同步

## 2.1.6
- 全新界面：统一设计系统，书架、书源四页签、找书发现、书籍详情、下载中心与任务详情重做，暗色与无障碍语义齐全
- 找书多书源有限并发、单源隔离与超时，搜索可停止，慢源不再阻塞其他书源
- 下载任务状态机与恢复更可靠：取消持久化、陈旧任务停放、构建与校验阶段可暂停取消，章节失败只影响该章
- EPUB 生成与校验补齐：元数据、样式与语言完整，结构校验更严，校验通过才入库
- 本地导入统一入口，原子写入与重复处理更安全，导入失败不毁已有文件
- 阅读器错误态更清楚，已删除书籍不再崩溃

## 2.1.5
- 原生脚本桥接修复，公共库入口不再丢失且不可被覆盖，自检以探针真实调用入口且不执行公共库，公共库同一次执行只初始化一次
- 发现关闭、未配置地址或动作脚本为空时不再发请求，明确提示配置问题
- 发现规则回退搜索规则时明确标注，不再静默复用
- 地址不存在不再重试或兜底重抓，原生请求 404 明确报错并记录诊断状态，不伪装成空列表
- 发现诊断字段补齐时间、状态码与脱敏配置摘要，分类与动作同样记录真实状态码，导出不含请求头或脚本原文
- 发现页书源选择改用稳定标识，同名配置不选错
- 脚本原型每源隔离，互不影响
- Java 类访问改为显式类白名单，整包放行已收紧，越界访问明确拒绝
- Cookie 拒绝写入公共后缀域名，登录状态不串站
- 导入覆盖已有书源或包内地址重复时先确认，取消不导入，完成提示区分新增与覆盖

## 2.1.4
- 原生脚本引擎多线程并行，批量校验不再连环超时
- 浏览器环境只在回退时创建并有独立预算
- 发现页分类与列表分别取消，旧请求不再覆盖新结果
- 发现请求增加整体时间预算，网络超时与无效重试收紧
- 发现页分类与列表的加载、错误和空结果分开显示
- 原生脚本作用域与同步请求治理修复，登录状态按站隔离回写
- 错误页、验证码页与登录页明确分类提示
- 发现页筛选自动生效，搜索与发现互不串扰

## 2.1.3
- 发现分类先生成动态请求头，失败明确报错
- 发现页点击分类才加载，切换时旧请求取消不覆盖
- 脚本按书源排队、不同书源有限并行
- 网络状态分类提示，不再盲目重试
- 浏览器兜底继承自定义请求头
- 恢复 HTTPS 证书校验
- 书源脚本改走原生 Rhino 引擎同步执行，批量校验不再连环超时
- Rhino 无法解析的脚本自动回退 WebView，死循环脚本会被超时终止

## 2.1.2
- 深修批量校验脚本无返回值，重试换通道并可重建脚本环境，失败带具体信息
- 未知 Packages 类调用不再中断整段脚本

## 2.1.1
- 修复批量校验时大量脚本无返回值，后续书源不再连带失败
- 校验结果可导出为文件并分享保存

## 2.1.0
- 修复书源管理页布局，入口与列表不再文字竖排
- 目录右侧新增快速滚动滑块，拖动按比例跳章节并显示百分比与章节名
- 修复发现页匹配到书籍却书名/链接为空的问题

## 2.0.9
- 新增完整书源编辑，六个页签规则均可修改保存
- 修复发现页对象形式脚本报语法错误

## 2.0.8
- 书源脚本每源隔离，连试多个书源后原本可用的不再连带失效
- 单个书源脚本异常只重置自身并自动恢复，不影响其他书源
- Cookie 按书源隔离，旧共享缓存已清理，登录失效时重新登录即可
- 兼容更多规则写法，发现分类与列表匹配更可靠
- 连接握手中断时自动换方式重试，提高成功率

## 2.0.7
- 修复书源脚本引擎失效，发现、搜索等页面不再整体报错
- 修复列表字段筛选的匹配准确性

## 2.0.6
- 修复部分页面中文乱码：按页面声明与内容自动识别编码
- 兼容更多列表规则写法：大小写前缀与字段存在筛选可正常执行
- 提高发现与搜索成功率：请求更接近浏览器，遇到验证页自动换方式重试

## 2.0.5
- 修复书源之间互相影响，试过一个后其他不再连带失效
- 脚本卡死超时后自动恢复，不再堵住全部书源
- 修复脚本后接列表规则不执行的问题
- 兼容更多书源脚本写法

## 2.0.4
- 书源脚本简繁转换生效
- 书源管理可逐个校验书源是否可用
- 粘贴书籍链接可自动匹配书源打开详情
- 网页验证后可继续执行需要页面内容的规则
- 支持更多书源加密规则

## 2.0.3
- 未完成下载后台定期检查提醒，打开应用自动恢复
- 下载完成、部分完成与失败有独立通知
- 书架可多选批量导出或批量删除
- 恢复备份时校验并修正阅读进度
- 大量此前不能用的书源规则现在可以执行：初始化、登录校验、脚本请求头、变量存取与分页地址
- 书源脚本接口与规则语法补齐，搜索、发现、目录与正文成功率提高

## 2.0.2
- 支持更多书源加密规则
- 网络连接失败自动重试增强
- 下载通知改为单条常驻通知
- 可扫描清理未引用的残留文件
- 网络类失败自动退避重试，其他失败明确提示
- 全局与单书源下载并发可在下载中心调整
- 下载任务可调优先级，排队按优先级进行
- TXT 导入自动识别编码与章节标题，转为电子书入书架

## 2.0.1
- 章节图片嵌入电子书，内容自动净化
- 新增下载中心，可暂停、继续、取消与重试
- 导入相同文件提示更明确
- 存储空间不足时提前提示
- 下载通知：后台可看进度，可暂停、继续、取消
- 下载任务详情：逐章状态与失败原因
- 空书架引导导入或找书
- 详情页可直接打开已下载的本地书籍
- 导入格式识别与不一致提示
- 本地文件缺失或损坏时明确提示

## 2.0.0
- V2 版本开始，可与旧版共存
- 推进下载可靠性与本地阅读体验
- 下载任务持久化，应用重启后自动恢复未完成下载
- 失败章节可单独重试，下载支持暂停与取消
- EPUB 入库前完整性校验，校验通过才加入书架
- 下载记录与书架书籍关联

## 1.1.6
- 更换应用图标为蓝色书本图标，设置页顶部字样改为 Wanx

## 1.1.5
- 修复坚果云等 WebDAV 服务同步报 Conflict（409）的问题：首次同步自动创建远程目录，不再使用加锁与条件覆盖，改为直接上传并回读校验
- WebDAV 同步失败时提示具体步骤与远程路径（如列目录/上传文件/上传数据库及对应目录），远程目录不存在时自动逐级创建后重试，中文与特殊字符文件名统一编码，远程书籍数量不再误报为 0

## 1.1.4
- 修复部分 WebDAV 服务同步时报 Conflict（409）中断的问题：建目录/上传/删除/查询遇到冲突时自动清理残留并重试，仍冲突时改为直接上传，不再直接报错中断
- 修复部分 WebDAV 服务同步失败的问题：服务器不支持条件覆盖/加锁时改为直接上传替换，并回读校验完整性，不再直接报错中断

## 1.1.3
- 修复部分 WebDAV 服务同步失败的问题：服务器不提供强 ETag 时改为弱校验（弱 ETag/文件大小/修改时间）继续同步，不再直接报错中断

## 1.1.2
- 书源内容纳入应用备份：导出备份包含书源、登录状态与章节缓存，恢复备份后书源可直接使用；旧备份无书源数据时不影响恢复

## 1.1.1
- 下载入书架的书没有封面：下载时一并抓取封面图并嵌入 EPUB，书架可正常显示封面，封面下载失败不影响书籍下载

## 1.1.0
- 下载全本改为多线程并发抓取章节（5 并发），失败章节自动重试
- 下载改为全局任务，返回上一页不会中断，重新进入详情页可看进度，完成自动入书架并提示
- 修复脚本库函数内通过 this 调用同库方法时报错的问题，this.java、this.cache 及 this.自定义方法均可正常调用
- 更多设置→外观新增底部导航栏 AI 按钮显示开关，关闭后立即隐藏
- 详情页封面不显示时回退使用搜索/发现结果的封面，加载失败显示占位图

## 1.0.9
- 修复发现页请求偶发 TLS 握手被中断的问题：自动重试 3 次并退避，补齐请求头，放宽连接超时，失败时提示网络连接失败请重试
- 发现页分类改为单行左右滑动，不再多行占屏
- 更新弹窗改为完整显示详细更新说明，不再只显示修复了已知问题
- 更新内容页改为完整显示本版更新列表，不再砍掉一半

## 1.15.0
- Feat(reader): Add realistic page curl for left-to-right horizontal EPUBs, including across chapters. Turning back lays the previous page back over the current one. Try it in Style → Page Turning Method (#1020) Thanks @stdinin
- Feat(reader): Add Cover for left-to-right horizontal EPUBs: slide the current page away or bring the previous page back over it
- Feat(reader): Add single-page and two-page layouts, continuous scrolling, and zoom for PDF and other fixed-layout books; fix rendering errors and restore the last reading position (#991) Thanks @Serprogramming
- Feat(reader): Create custom highlight colors and filter annotations by color (#1040) Thanks @ihateninjas258
- Feat(notes): Export and import annotations for individual books as JSON. Book matching uses MD5, title, and author so notes can move between devices (#898, #911)
- Feat(search): Add in-app search results with configurable search engine and display modes (#894)
- Feat(linux): Download Linux AppImage and tar.gz packages with the CEF reader (#952)
- Perf(reader): Animate Slide and Cover on page-sized layers without moving the live reading viewport during the animation. Update reading progress only when a turn completes
- Fix(reader): Keep text and inline images in the same positions during and after EPUB page turns
- Improve(reader): Give Slide and Cover a soft moving page-edge shadow that disappears when the turn ends
- Fix(reader): Keep rapid horizontal swipes in page-turn animations instead of letting the reading track scroll freely
- Fix(reader): Preserve text selection when advancing across pages within an EPUB chapter
- Fix(reader): Keep wallpaper patterns continuous across the curl crease and give the reverse side a matte finish
- Fix(reader): Fall back to Slide if the saved page-turn setting is unrecognized
- Fix(reader): Reduce cross-page selection jitter and ignore callbacks from old selections (#1040) Thanks @ihateninjas258
- Fix(windows): Keep reading without repeated battery errors when battery status is unavailable (#1041)
- Ci(android): Resolve the Android App Bundle from the project root during Play testing releases
- Perf(reader): Speed up table-of-contents generation in large books (#1042) Thanks @zolicat
- Fix(backup): Verify ZIP backups before restoring on restart, and keep the original library (#1043) Thanks @zolicat
- Fix(webdav): Verify database snapshots before publishing and preserve the remote copy when safe replacement is not supported (#1044) Thanks @zolicat
- Fix(windows): Verify custom storage migrations on restart and keep the original library as a backup (#1035)
- Feat(l10n): Add Persian translation and a language-picker entry (#1014)
- Feat(l10n): Add Vietnamese translation and a language-picker entry (#1016)
- Fix(reader): Keep horizontal EPUB swipes on page boundaries when animations are off (#899)
- Fix(webdav): Use separate visible folders for connection tests and clean up after failures (#1023)
- Fix(windows): Use the system's normal shutdown path to avoid hanging after the window closes (#1009)
- Fix(pdf): Skip invalid outline bookmarks so they do not block PDF imports (#1037)
- Fix(reader): Preserve paragraph spacing above 3 when reloading book styles (#1036)
- Fix(ai): Skip blank keys during API key rotation (#1025)
- Fix(reader): Keep oversized images within the content area in continuous scroll mode while preserving their aspect ratio (#1001) Thanks @mattuylee
- Fix(desktop): Hide the window immediately on close and bound resource cleanup with timeouts to avoid shutdown freezes (#1000) Thanks @1Cookie2gavh
- Fix(log): Keep the app usable when log files cannot be created, written, read, or exported (#999) Thanks @1Cookie2gavh
- Feat(ai): Add Requesty as a built-in OpenAI-compatible AI service (#994) Thanks @1Cookie2gavh
- Fix(l10n): Restore day-count plurals in Traditional Chinese reading statistics (#993) Thanks @owgreen-dev
- Ci(android): Play Store beta CI now completes Closed testing (alpha) and Open testing (beta) tracks so testers can download without a Console roll-out
- Ci(android): Play Store alpha uploads to the internal track now publish as completed so testers can download without a Console roll-out
- Fix(sync): Reject WebDAV database upload when the local library has no non-deleted books, to avoid wiping the cloud library with an empty DB (#911, #898 mitigation)
- Fix(webdav): Follow 301/307/308 redirects (vendored webdav_client) so AList-style redirect strategies work (#345)
- Fix(android): Optional setting to trust user-installed / custom CA certificates for HTTPS WebDAV (e.g. private Nextcloud) (#719)
- Feat(sync): WebDAV URL hint — fill a writable directory; the app creates `anx/` under it
- Feat(android): Long-press expands CJK selection to a word (Intl.Segmenter); selection handles remain freely draggable
- Fix(reader): Honor writing-direction setting for EPUBs that set writing-mode on body (e.g. vertical Japanese books) (#867)
- Fix(log): Silence Chromium iframe sandbox WebView warning that already had an ignore entry but failed exact match due to trailing period (#877)
- Ci: Upgrade lock-threads to v6 and use github.token so lock-closed-issues stops failing daily on long GITHUB_TOKEN secrets
- Feat(ai): Add configurable delay threshold for auto-summary when reopening a book (#922)
- Feat(ai): Make custom user prompts available in the Home AI tab for parity with reader AI (#853)
- Fix(bookshelf): Show book file format in detail metadata so users can see the extension inside the app (#910)
- Feat(network): Add global HTTP proxy support in advanced settings (#838) Thanks @dddXzz
- Feat(network): Add HTTP proxy connectivity test feature (#838) Thanks @dddXzz
- Fix(reader): Fix Android selection auto-page turn — continuous turns and missed turns when dragging across pages (#875) Thanks @addtion99
- Fix(l10n): Update Russian translation (#874) Thanks @Xapitonov
- Fix(ai): Avoid native WebView2 crash when running book content search on Windows (#978) Thanks @bazzdug-arch
- Perf(reader): Reduce Android reading-page scroll jank by deferring relocate during scroll (#914) Thanks @dddXzz
- Fix(reader): Restore reader keyboard focus after clearing text selection / closing context menu (#967, #966) Thanks @zyx-31415
- Fix(reader): Open selection menu on single-word long-press on Android (#990, #968, #900) Thanks @tobernguyen
- Fix(sync): Strip special characters (e.g. # @ $ %) from file names on import so WebDAV servers like Jianguoyun accept uploads (#989)
- Feat(appearance): Disable open-book animation, page transitions, and dialog motion when e-ink mode is on (#986)
- Fix(bookshelf): Make group rename more obvious with an edit icon (#972)
- Fix(ai): Preserve Gemini thought_signature across tool-call round-trips so thinking models work with tools (#977)
- Fix(reader): Page-turn keys clear selection and turn pages instead of panning while text is selected (#966)
- Fix(ai): Null-safe custom provider config parsing and clearer errors when required fields or response shape are invalid (#868)
- Fix(ai): Quick prompt chips insert into the composer for editing; long-press still sends immediately (#969)
- Fix(ai): Make the Add Prompt button in AI settings full-width to match the surrounding rows
- Fix(ai): Fix AI settings showing a grey error screen on fresh installs and provider edits failing to save, by restoring generated AiProvider JSON serialization with lenient converters
- Chore(android): Target Android 16 (API 36) and upgrade to Google Play Billing Library 8 to meet Google Play requirements
- Feat(developer): Preview experimental controls, surfaces and overlays in Developer Options. This is a preview only and does not replace the app interface

- Feat(reader): 新增仿真翻页：从左到右的横排 EPUB 可跨章节卷页，向后翻时将上一页盖回。入口：阅读器「样式 → 翻页方式」(#1020) 感谢 @stdinin
- Feat(reader): 新增覆盖翻页：横排 EPUB 向前移开当前页，向后将上一页盖回来（从左到右阅读）
- Feat(reader): PDF 等固定版式书籍新增单页、双页、连续滚动和缩放，并修复渲染错误与阅读位置恢复 (#991) 感谢 @Serprogramming
- Feat(reader): 新增自定义高亮颜色，并可按颜色筛选批注 (#1040) 感谢 @ihateninjas258
- Feat(notes): 支持按书以 JSON 导入和导出批注。通过文件 MD5、书名和作者匹配，便于在不同设备间迁移 (#898, #911)
- Feat(search): 支持应用内搜索结果显示，可配置搜索引擎和显示方式 (#894)
- Feat(linux): 新增 Linux AppImage 和 tar.gz 安装包，内置 CEF 阅读器 (#952)
- Perf(reader): 滑动和覆盖翻页使用页宽图层，动画不拖动正文视口；翻页完成后才更新进度
- Fix(reader): 修复 EPUB 翻页动画中与落定后文字和行内图片位置不一致的问题
- Improve(reader): 滑动和覆盖翻页加入随纸边移动的柔和阴影，翻页结束后消失
- Fix(reader): 修复横排 EPUB 快速连续滑动时退出翻页动画、变成自由滚动的问题
- Fix(reader): 保留 EPUB 同一章节内的跨页选区
- Fix(reader): 仿真翻页的壁纸图案在折痕上保持连续，纸背采用哑光效果
- Fix(reader): 无法识别已保存的翻页方式时回退到滑动翻页
- Fix(reader): 缓解跨页选字抖动，并忽略旧选区的延迟回调 (#1040) 感谢 @ihateninjas258
- Fix(windows): 无法读取电量时，阅读器不再反复触发电量查询错误 (#1041)
- Ci(android): Play 测试发布从项目根目录查找 Android App Bundle
- Perf(reader): 加快大型书籍的目录生成 (#1042) 感谢 @zolicat
- Fix(backup): 验证 ZIP 备份后在重启时恢复，并保留原书库 (#1043) 感谢 @zolicat
- Fix(webdav): 校验数据库快照后再发布，服务端不支持安全替换时保留原备份 (#1044) 感谢 @zolicat
- Fix(windows): 在重启时验证自定义存储迁移，并保留旧书库作为备份 (#1035)
- Feat(l10n): 新增波斯语翻译和语言设置入口 (#1014)
- Feat(l10n): 新增越南语翻译和语言设置入口 (#1016)
- Fix(reader): 修复关闭翻页动画时横滑 EPUB 卡在两页之间的问题 (#899)
- Fix(webdav): 为每次连接测试创建独立的可见目录，失败后也尝试清理 (#1023)
- Fix(windows): 使用系统正常退出流程，避免关闭窗口后进程卡住 (#1009)
- Fix(pdf): 跳过目录中失效的书签，避免它们阻断 PDF 导入 (#1037)
- Fix(reader): 重新加载书籍样式时保留大于 3 的段间距 (#1036)
- Fix(ai): 轮换 API 密钥时跳过空白密钥 (#1025)
- Fix(reader): 连续滚动模式下将过大图片限制在内容区域内，并保持图片比例 (#1001) 感谢 @mattuylee
- Fix(desktop): 关闭时立即隐藏窗口，并为资源清理设置超时，避免退出卡顿 (#1000) 感谢 @1Cookie2gavh
- Fix(log): 日志文件无法创建、写入、读取或导出时安全降级，避免应用卡死或异常 (#999) 感谢 @1Cookie2gavh
- Feat(ai): 新增内置 Requesty AI 服务，支持 OpenAI 兼容接口 (#994) 感谢 @1Cookie2gavh
- Fix(l10n): 修复繁体中文阅读统计中的天数复数显示 (#993) 感谢 @owgreen-dev
- Ci(android): Play 商店 beta CI 现会将版本同步发布到 Closed testing（alpha）与 Open testing（beta）并设为 completed，测试者无需在 Console 手动发布即可下载
- Ci(android): Play 商店 alpha 上传至 internal 轨道时自动设为 completed，测试者无需在 Console 手动发布即可下载
- Fix(sync): 本地书库无未删除书籍时拒绝上传 WebDAV 数据库，避免用空库覆盖云端 (#911, #898 缓解)
- Fix(webdav): 跟随 301/307/308 重定向（vendored webdav_client），兼容 AList 等 302 策略 (#345)
- Fix(android): 新增可选设置以信任用户安装/自定义 CA 证书，便于私有 Nextcloud 等 HTTPS WebDAV (#719)
- Feat(sync): WebDAV URL 提示——填写可写入目录，应用会在其下创建 `anx/`

- Feat(android): 长按单字 CJK 选区通过 Intl.Segmenter 扩展为词语，仍可自由拖动手柄调整选区
- Fix(reader): 修复部分 EPUB（如在 body 上设置竖排 writing-mode）忽略写作方向设置的问题 (#867)
- Fix(log): 修复因句末句点导致精确匹配失败、未能屏蔽 Chromium iframe sandbox WebView 警告的问题 (#877)
- Ci: 升级 lock-threads 至 v6 并改用 github.token，避免 lock-closed-issues 因过长 GITHUB_TOKEN 每日失败
- Feat(ai): 新增自动摘要延迟阈值配置，可控制重新打开书籍时的摘要触发时机 (#922)
- Feat(ai): 让自定义用户提示词在首页 AI 标签页中可用，并与阅读器 AI 保持一致 (#853)
- Fix(bookshelf): 在书籍详情元数据中显示文件格式，方便用户在应用内查看扩展名 (#910)
- Feat(network): 新增全局 HTTP 代理支持，可在高级设置中配置代理服务器地址和端口 (#838) 感谢 @dddXzz
- Feat(network): 新增代理连接测试功能 (#838) 感谢 @dddXzz
- Fix(reader): 修复 Android 选区跨页自动翻页的连续翻页与漏翻问题 (#875) 感谢 @addtion99
- Fix(l10n): 更新俄语翻译 (#874) 感谢 @Xapitonov
- Fix(ai): 修复 Windows 上书籍内容搜索触发原生 WebView2 崩溃的问题 (#978) 感谢 @bazzdug-arch
- Perf(reader): 优化 Android 阅读页滚动卡顿，滚动期间推迟 relocate (#914) 感谢 @dddXzz
- Fix(reader): 修复清除选区/关闭上下文菜单后阅读器键盘焦点未恢复的问题 (#967, #966) 感谢 @zyx-31415
- Fix(reader): 修复 Android 长按选中单字不弹出菜单的问题 (#990, #968, #900) 感谢 @tobernguyen
- Fix(sync): 导入时移除文件名中的特殊字符（如 # @ $ %），避免坚果云等 WebDAV 拒绝上传 (#989)
- Feat(appearance): 开启墨水屏模式时关闭开书动画、页面转场与弹窗动画 (#986)
- Fix(bookshelf): 分组重命名入口增加编辑图标，更加明显 (#972)
- Fix(ai): 修复 Gemini 工具调用时缺失 thought_signature 导致思考模型报错的问题 (#977)
- Fix(reader): 选中文本时方向键/翻页键先清除选区再翻页，避免页面平移 (#966)
- Fix(ai): 自定义供应商配置解析更空安全，并在必填项或响应格式异常时给出明确错误 (#868)
- Fix(ai): 快捷提示词芯片点击写入输入框以便编辑，长按仍可立即发送 (#969)
- Fix(ai): AI 设置中“添加提示词”按钮改为占满整行，与上下设置项对齐
- Fix(ai): 修复全新安装时 AI 设置页灰屏、供应商增删改无法保存的问题（恢复 AiProvider 生成式 JSON 序列化并保留宽松解析）
- Chore(android): 目标 SDK 升级到 Android 16（API 36），并升级到 Google Play Billing Library 8，满足 Google Play 上架要求
- Feat(developer): 开发者选项可预览实验性控件、容器和弹层。仅供预览，不会替换应用界面

## 1.14.0
- Fix(translate): Remove legacy Microsoft reverse-engineered translation service and migrate saved full-text translation preference to Microsoft Azure API
- Fix(l10n): Remove legacy Microsoft translation localization entries
- Feat(ai): Support separate AI reasoning content with lightweight collapsible thinking UI in chat and stream views (#787)
- Feat(reader): Add background image fit mode setting with cover and stretch options
- Feat(appearance): Add setting to toggle action button labels visibility in selection context menu
- Feat(reader): Add background image blur and opacity controls in reading settings (#753)
- Feat(tts): Add Narrator option to text selection toolbar to start TTS from selected text (#794) Thanks @deskangel
- Feat(tts): Add click to pause/resume TTS playback on currently reading text (#794) Thanks @deskangel
- Feat(tts): Add floating action button in reader for quick TTS controls (previous, pause/resume, next, stop) (#723)
- Feat(reader): Add Ctrl+[ and Ctrl+] page turning shortcuts on macOS, support Logitech Options+ mouse button mapping (#794) Thanks @deskangel
- Feat(ai): Add global AI RPM rate limiting in AI service layer
- Feat(ai): Add AI Provider Configuration Center with support for OpenAI-compatible, Claude, and Gemini protocols
- Feat(ai): Support multiple API keys per provider with round-robin rotation
- Feat(ai): Add provider-level reasoning_effort configuration with auto mode and advanced settings entry
- Feat(ai): Add provider test connection with streaming preview
- Feat(ai): Add AI chat display mode settings with adaptive, split, and popup options
- Feat(ai): Add resizable AI panel with drag to resize, sizes persisted
- Feat(ai): Add AI panel position settings (bottom/right) for non-popup modes
- Feat(ai): Add font size setting for AI chat via three-dot menu
- Feat(ai): Add quick model switcher in AI chat input bar (tune icon button)
- Feat(ai): Add model picker in provider detail page with showMenu dropdown after fetching
- Fix(ui): Fix context menu action buttons layout and icon color issues when labels are hidden
- Fix(reader): Fix background image effects not applying and switch reader background fill mode to cover (#753)
- Fix(reader): Fix RangeError crash when read theme color is null/invalid (#759)
- Fix(tts): Fix TTS type selection having no effect when changed in reading interface (#794) Thanks @deskangel
- Fix(tts): Fix incorrect reading position after modifying pitch or rate (#794) Thanks @deskangel
- Fix(tts): Fix crash when SystemTts speak() receives null text from WebView
- Fix(ai): Fix unable to use AI for full-text translation
- Fix(ai): Fix test connection using default provider instead of current provider
- Fix(ai): Fix AI crash prevention by adding guards for null webViewEnvironment on Windows
- Fix(ai): Fix type cast error when using Gemini AI with tools (#747)
- Fix(reader): Desktop resource lifecycle, WebView stability, and scroll UX optimization (#790) Thanks @yi124773651
- Fix(reader): Fix window close cleanup to properly stop server, dispose WebView2, close database, and destroy window
- Fix(reader): Add scroll debounce mechanism for smoother page turning experience
- Fix(reader): Fix image saving permission issue on Android 10+ devices by removing unnecessary storage permission requests (#793)
- Fix(reader): Disable WebView2 right-click context menu (back, reload, save as, print) on Windows (#746)
- Feat(tts): Add adjustable TTS speed, pitch, and volume settings with slider controls
- Feat(tts): Add system TTS engine selection with dropdown picker in TTS settings
- Feat(tts): Add TTS voice selection with language filtering based on device locale
- Feat(reader): Add long press to select text in EPUB reader for highlighting and note-taking
- Fix(reader): Fix text selection not working properly on Android devices
- Fix(reader): Fix crash when opening corrupted EPUB files with invalid metadata
- Feat(settings): Add reading theme customization with custom background colors and text colors
- Feat(settings): Add font size and line height adjustment in reading settings
- Fix(settings): Fix settings not persisting after app restart on iOS devices
- Feat(sync): Add WebDAV sync support for reading progress and bookmarks
- Fix(sync): Fix sync conflicts when multiple devices modify the same book
- Feat(import): Add support for importing CBZ comic book archives
- Fix(import): Fix PDF import failing for files with special characters in filename
- Feat(export): Add highlight and note export to Markdown format
- Fix(ui): Fix dark mode colors not applying correctly in some settings screens
- Feat(search): Add full-text search within EPUB books with result highlighting
- Fix(search): Fix search results not updating when switching between books
- Feat(collections): Add custom collections with drag-and-drop book organization
- Fix(collections): Fix collection order resetting after app update
- Feat(stats): Add reading statistics dashboard with daily/weekly/monthly views
- Fix(stats): Fix reading time calculation including background time on Android
- Feat(backup): Add automatic backup scheduling with configurable intervals
- Fix(backup): Fix backup file corruption when backup is interrupted
- Feat(ui): Add smooth page turn animations with customizable transition styles
- Fix(ui): Fix flickering when turning pages in fast scrolling mode
- Feat(accessibility): Add screen reader support for all major UI elements
- Fix(accessibility): Fix focus traversal order in settings menus
- Feat(i18n): Add Turkish, Romanian, and Ukrainian translations
- Fix(i18n): Fix missing translations for AI-related settings in all languages
- Feat(developer): Add debug logging toggle in advanced settings
- Fix(developer): Fix crash reports not including device information on Android 14+
