# 发布策略

## 默认不发布

开发阶段允许 CI 自动执行检查和构建，但推送分支、合并 `main` 都不自动创建 GitHub Release。发布使用 `.github/workflows/release.yml`：响应版本 tag（包括 alpha/beta/rc 预发布以及正式版 `vMAJOR.MINOR.PATCH`），校验 tag 与 VERSION 和 main 一致，按自上一个已公开 Release 以来的变更核对对应组件的 CI 证据，并行构建/测试并附上 Android 客户端正式签名安装包与发布说明，并同时向 GHCR 发布中枢容器镜像。

只有用户明确提出“发布预览版/测试版”或“发布正式版”时，才执行对应的发布流程；发布动作必须包含版本校验、目标平台构建、测试、资产校验、中文更新说明和回滚说明。

## 并行验证与最终发布

- `prepare` 只校验 tag、`VERSION`、main 祖先、已有 Release 状态和 CI 证据；Go/Web、Android 签名、容器镜像分为并行 job。Go/Web 与 Android 构建 job 只有读权限；镜像 job 仅额外拥有 `packages: write` 用于推送 staging；最终 `publish` 才拥有 `contents: write`、`packages: write` 和发布写权限。
- 变更范围由 `scripts/change_scope.py` / `scripts/ci-scope.py` 计算；缺失 base/head、无法合并比较、未知路径、共享协议、数据库、脚本或 workflow 变更一律按全量验证。发布证据按上一已公开 Release 到目标提交的累计变更，绑定到实际改变对应组件的最新提交；无法确定历史时要求全部必需检查落在发布提交上。
- 容器镜像只构建一次并推送唯一 staging 标签；Trivy 对最终待发布 digest 的 `linux/amd64` 与 `linux/arm64` 两个平台分别扫描，扫描通过后才允许最终发布 job 提升版本 tag。
- Android APK 在签名构建后核对包名、`versionName`、按 `VERSION` 计算的单调 `versionCode`，以及 `android/release-signing-cert.sha256` 固定的发布证书 SHA-256。签名密钥只在 Android 构建 job 使用，不随产物或缓存传递。
- 最终发布 job 等待 Go/Web、Android、镜像和准备 job 全部成功，下载并校验 APK/部署归档的 SHA-256 与镜像 digest，确认草稿资产恰好两项后，复用同一 staging digest 创建/恢复草稿、提升版本 tag 并公开 Release。禁止另建一个未扫描的镜像。
- 更新清单与官网由 Release 成功后的独立 `workflow_run` 触发；官网不再阻塞发布工作流，也不阻塞清单。发布触发的官网部署固定到对应 Release 提交，并核对 `VERSION`、tag 指向和已公开 Release；`main` 上的官网改动只在当前 `VERSION` 已有已公开 Release 时部署。官网失败不会改变已完成发布的 feed。

## 版本与 Release 类型

以下版本创建 GitHub **Pre-release**：

- `vMAJOR.MINOR.PATCH-alpha.N`；
- `vMAJOR.MINOR.PATCH-beta.N`；
- `vMAJOR.MINOR.PATCH-rc.N`。

不带预发布后缀的 `vMAJOR.MINOR.PATCH` 创建正式 **GitHub Release**（stable），并向 GHCR 打 `latest` 标签。除非用户明确要求正式版，否则不能把任何版本标为 stable。

## 发布资产与交付形式

1. **Release 资产严格为两项**：后续新版本发布正式签名的 Android APK（`hongshu-android-v<version>.apk`）与未签名 iOS IPA（`hongshu-ios-v<version>.ipa`）。中枢服务通过 GHCR 镜像交付，不再上传部署 `.tar.gz` 压缩包、独立 Linux 二进制工具包、`IMAGE.json`、`SHA256SUMS`、`RELEASE_NOTES.md` 或其他辅助文件。已发布 Release 的既有资产和正文保持不变。
2. **发布说明与校验**：后续新版本的 Release 正文沿用 `docs/releases/<tag>.md` 的中文说明，至少包含 `本次更新` 和 `快捷下载`，并提供与 `hongshu-android-v<version>.apk`、`hongshu-ios-v<version>.ipa` 一致的直接下载链接。镜像 digest、源码 SHA 与两项资产哈希写入正文末尾的隐藏恢复日志，不作为公开资产；恢复时下载两项资产并重新校验。
3. **中枢服务镜像**：中枢 Docker 容器镜像自动构建并推送到 GitHub Container Registry（`ghcr.io/<owner>/hongshu`），按版本号打标（例如 `ghcr.io/igngserver/hongshu:0.1.0-alpha.5`，正式版额外提供 `latest` 标签）。用户的部署流程不依赖本地源代码构建，而是直接拉取带版本号或 `latest` 标签的镜像。

任何签名密钥、数据库密码、推送密钥或实际短信数据只能通过受控 Secret/环境提供，不能进入发布说明或构建日志。

## 部分发布与不可变性

APK/说明/部署归档与镜像 staging 可在并行 job 中预检；staging 镜像只允许使用唯一非版本标签，版本 tag 与公开 Release 必须等待全部 job 成功。
所有 job 成功后，记录镜像 digest、源码 SHA 和资产哈希至 Release 正文的隐藏恢复日志；完整资产集（部署归档和 APK）先上传草稿 Release，再按 digest 提升两个版本标签，最后公开 Release；仅 stable 随后更新 latest。不要根据重新构建的同名镜像覆盖版本标签。

草稿完整但提升中断：重跑工作流下载原草稿、校验两项资产哈希和源码身份，复用原 digest；已存在同 digest 标签跳过，
不同 digest 或缺失校验资产立即阻止。草稿上传一半、仅有 staging 无草稿、或旧流程留下无草稿版本标签时，
需人工核对并补齐，不自动删除/覆盖任何资产；无草稿且仅有一个版本标签时直接阻止，两个版本标签同 digest 的人工恢复仍可复用原 digest。已公开 Release 不接受重跑；若最后 latest 更新失败，
由维护者核对隐藏恢复日志中的镜像 digest 后显式授权将 latest 指向该 digest，不重新发布版本。
GHCR 与 GitHub Release 无跨服务原子事务，提升期间版本镜像可能先可见；但对应的完整已验证资产已在草稿中保留。
以上测试只模拟故障；正式发布仍需用户明确要求，并且不得改写既有 tag/Release。

## 手动恢复入口

发布工作流在镜像构建/扫描、APK 签名和资产预检全部成功后，才会创建或复用 GitHub draft Release；staging 镜像可在并行阶段单独推送，但不得先打版本 tag。若发布在这一步之后中断，可从 Actions 手动运行 `Hongshu release`，输入同一个既有版本 tag 恢复；流程会校验 draft、校验和、提交来源及镜像 digest，不会覆盖已发布 Release 或已有版本 tag。

手动恢复必须检出输入 tag 的源码；构建前校验工作区 HEAD 与 tag 指向的提交完全一致，不能仅凭相同 VERSION 将当前分支源码标记为旧 tag 的产物。

同一个 tag 一旦成为已发布 Release，或其版本镜像 tag 已指向不同 digest，恢复流程会停止。不得删除、覆盖或强制重建已发布 tag；应按版本规则准备下一个预发布版本。
