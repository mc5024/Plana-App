# Plana App 隐私政策

生效日期:2026-12-06

Plana App(下称「本 App」)是 NovelAI 图像生成的第三方客户端。本政策说明本 App 处理哪些数据、发往哪里。

## 存在你手机上的数据

生成的图片、提示词、灵感库、Vibe 库、AI 助手对话与设置都保存在你的手机里。你填写的 NovelAI 账号凭据或 API 密钥、AI 助手自定义接口密钥及 Plana 会话令牌保存在 iOS 钥匙串(Keychain)里,不参与应用内任何云端/本地备份导出。若你连接 Google 云端硬盘,本 App 会在本地设置文件里记录对应的 Google 账号邮箱用于界面展示与自动续签。

本 App 不含广告、统计或崩溃上报 SDK,不收集设备标识。

## 发往网络的数据

- **NovelAI / 你填写的接口**:出图、超分、Vibe 编码、账号登录等请求直接发往 NovelAI 官方或你自己设置的第三方接口(含 OpenAI 兼容中转)。若你手动开启「官方接口代理」,官方直连请求(含登录派生密钥、访问令牌、提示词与参考图)会经 Plana 代理节点(`novelai.sora214.top`)转发至 NovelAI。
- **Plana 服务(`nai.sora214.top`)**:
  - **未绑定账号时**:为提供基础能力,本 App 会向 Plana 服务发起版本更新检查(附带 `X-App-Version` 客户端版本号)、前台定时拉取 NovelAI 服务状态、编辑器标签补全/翻译/语义搜词(可在编辑器设置中切换为纯离线词库),以及当你主动使用免费 AI 助手通道或角色筛选工具时转发相应对话/检索词。
  - **绑定 Plana 账号后(可选)**:你主动发起的云端备份(灵感库及其预览图、Vibe 库)会保存在 Plana 服务器及其使用的 Cloudflare R2 存储里;AI 助手经 Plana 模型通道或出图渠道发出的内容会转发给对应模型服务;你发布到公共库的内容对其他用户公开。
- **AI 助手自填接口(可选)**:若你在 AI 助手中配置 OpenAI、Google Gemini、Anthropic Claude、DeepSeek、OpenRouter 或其他自定义端点,对话、附图与密钥将直接发往你配置的目标服务商。
- **DanbooruSearch(可选)**:提示词编辑器里打中文时,补全会把正在输入的那个词发给 DanbooruSearch 的在线实例(`sakizuki-danboorusearch.hf.space`,托管在 Hugging Face)做语义搜索;问不到时改发给 Plana 服务。只发这个词,不发整段提示词,也不带账号信息;填了 DanbooruSearch Key 时附上 Key。停手一会儿(默认 0.6 秒)、输入法选完字才发;问回来的结果存在本机,同一个词 30 天内不再发。在编辑器设置里关掉「在线语义联想」后不再发送。
- **Danbooru(在线画廊)**:浏览 Danbooru / Safebooru 时,请求直接发往 `danbooru.donmai.us` 及其图床。在在线画廊「API Key」里填了 Danbooru 账号时附上用户名和 API Key;请求标识(User-Agent)按 Danbooru 对接口调用方的要求带上本 App 的名字、版本和你的 Danbooru 账号数字 ID(填了用户名和 Key 时自动读取,也可单独填写;都没填就不带)。这个 ID 只发给 donmai.us。
- **只读资料来源(按需)**:浏览法典图鉴时会直连 `novelai.quicktagcloud.com` 与 `assets.quicktagcloud.com`;查看词条 Wiki 与例图时会直连 `danbooru.donmai.us` 与 `safebooru.org`。上述请求均不携带任何账号凭据。
- **Google 云端硬盘(可选)**:见下节。

## Google 云端硬盘备份

连接 Google 账号后,本 App 只申请 `https://www.googleapis.com/auth/drive.appdata` 这一项权限,用来在你的云端硬盘里读写本 App 自己的隐藏备份数据(灵感库、预览图、Vibe 库)。本 App 看不到、也不会读取或修改你云端硬盘里的其他文件。

- 备份数据从你的手机直接传到 Google,不经过 Plana 服务器;授权令牌由手机上的 Google Play 服务管理。
- 从 Google API 获得的数据只用于备份与恢复,不会出售、不会用于广告,也不会转交给第三方。本 App 对 Google API 所获信息的使用和转移遵守 [Google API 服务用户数据政策](https://developers.google.com/terms/api-services-user-data-policy),包括其中的「有限使用」要求。
- 你可以随时在本 App 里断开 Google 账号,或在 [Google 账号权限页面](https://myaccount.google.com/permissions) 撤销授权。要删除备份数据,可在 Google 云端硬盘的「设置 → 管理应用 → Plana App」里删除隐藏的应用数据。

## 联系

有问题请在 [GitHub Issues](https://github.com/mc5024/Plana-App/issues) 提出。本政策如有变动,会更新此页面并修改生效日期。

---

# Plana App Privacy Policy

Effective date: 2026-12-06

Plana App ("the App") is an unofficial client for NovelAI image generation. This policy explains what data the App handles and where it goes.

**On your device.** Generated images, prompts, the inspiration library, the Vibe library, AI assistant conversations and settings are stored on your phone. Your NovelAI credentials or API keys, custom AI assistant API keys and Plana session token are stored in the iOS Keychain and are never included in in-app cloud or local backups. If you connect Google Drive, your Google account email is stored in local app settings for display and token reuse. The App contains no advertising, analytics or crash-reporting SDKs and does not collect device identifiers.

**Over the network.**
- **NovelAI / custom endpoints.** Generation, upscaling, Vibe encoding and login requests go directly to NovelAI or to the third-party endpoint you configure (including OpenAI-compatible relays). If you manually enable the optional official proxy, official requests (including derived login keys, access tokens, prompts and reference images) are relayed to NovelAI through the Plana proxy (`novelai.sora214.top`).
- **Plana service (`nai.sora214.top`).** Even without linking a Plana account, the App contacts Plana for app update checks (sending the `X-App-Version` header), periodic NovelAI service status polling while foregrounded, editor tag completion/translation/semantic search (can be switched to offline-only in editor settings), and free AI assistant channels or role-filtering tools when you invoke them. After linking a Plana account (optional), cloud backups you start (inspiration library with previews, Vibe library) are stored on the Plana server and its Cloudflare R2 storage; AI assistant messages and image requests sent through Plana channels are forwarded to the corresponding model provider; content you publish to the public library is visible to other users.
- **Custom AI assistant endpoints (optional).** If you configure OpenAI, Google Gemini, Anthropic Claude, DeepSeek, OpenRouter or another custom endpoint, messages, attached images and API keys go directly to that provider.
- **DanbooruSearch (optional).** When you type Chinese in the prompt editor, completion sends the word being typed (only that word, never the whole prompt or any account data; plus your DanbooruSearch key if you entered one) to the online DanbooruSearch instance on Hugging Face for semantic search, falling back to the Plana service. It is sent only after you pause typing (0.6 s by default) and the input method has committed the word, and results are cached on the device so the same word is not sent again for 30 days; turn off "online semantic completion" in the editor settings to stop this.
- **Danbooru (online gallery).** When you browse Danbooru or Safebooru in the online gallery, requests go directly to danbooru.donmai.us and its image CDN; if you entered a Danbooru account there, they carry your username and API key, and, as Danbooru asks of API clients, the User-Agent carries the App's name, version and your numeric Danbooru user ID (read automatically from your username and key, or entered on its own; left out if you entered neither). The ID is sent only to donmai.us.
- **Read-only reference sources (on demand).** Browsing the Codex connects to `novelai.quicktagcloud.com` and `assets.quicktagcloud.com`; viewing tag wiki and sample previews connects to `danbooru.donmai.us` and `safebooru.org`. No account credentials are sent to these hosts.

**Google Drive backup.** When you connect a Google account, the App requests only the `https://www.googleapis.com/auth/drive.appdata` scope, to read and write its own hidden backup data in your Google Drive. It cannot see, read or modify any other files in your Drive. Backups go directly from your phone to Google, not through the Plana server; access tokens are managed by Google Play services on your phone. Data obtained from Google APIs is used only for backup and restore, is never sold, used for advertising or transferred to third parties. The App's use and transfer of information received from Google APIs adheres to the [Google API Services User Data Policy](https://developers.google.com/terms/api-services-user-data-policy), including the Limited Use requirements. You can disconnect at any time in the App or revoke access on your [Google Account permissions page](https://myaccount.google.com/permissions); to delete the backup data, go to Google Drive Settings → Manage apps → Plana App and delete its hidden app data.

**Contact.** Please open an issue on [GitHub](https://github.com/mc5024/Plana-App/issues). If this policy changes, this page and its effective date will be updated.
