# 托管与部署（Cloudflare Pages）

> 正式站点：<https://hongshu.igng.net/>。站点源码在产品仓库 `hongshu/website/`，部署由
> `.github/workflows/website.yml` 完成。旧的独立仓库 `IGNGserver/hongshu-website` 已归档。

## 当前配置

| 项 | 值 |
| --- | --- |
| Pages 项目 | `hongshu-website`（Direct Upload，2026-10-25 创建） |
| 部署来源 | `IGNGserver/hongshu` 的 `website/` |
| 部署工作流 | `.github/workflows/website.yml` |
| 生产分支 | `main` |
| 构建和检查 | 在 `website/` 下执行 `python3 scripts/check-site.py` |
| 发布目录 | `website/site/` |
| 自定义域名 | `https://hongshu.igng.net/`（zone `igng.net`，2026-10-25 绑定） |
| 默认别名 | `https://hongshu-website.pages.dev/`（保留） |
| DNS | proxied CNAME `hongshu.igng.net` → `hongshu-website.pages.dev` |

站点没有 npm 前端依赖。`website/scripts/check-site.py` 在部署前从根目录 `VERSION` 渲染版本化文件到
`site/`，再检查元信息、本地引用、锚点、外链与体积预算。`website/package.json` 只用于固定部署工具的包边界。

## 自动部署

`website.yml` 在这些时机运行：

- `push` 到 `main` 且改动涉及 `website/**`：检查；只有当当前 `VERSION` 对应的 tag 是 `main` 祖先且已有已公开 Release 时才部署，否则只检查并等待发布；
- `Hongshu release` 工作流成功后的 `workflow_run`：下载该次发布上传的 `release-publication` 元数据，检出发布提交，校验 `VERSION`、tag 指向和已公开 Release 后，以该发布 tag/提交对应的源码部署；
- `pull_request`：只跑静态检查，不部署；
- `workflow_dispatch`：手动检查；仅当当前 `VERSION` 已有已公开 Release 时部署。

发布工作流不再发送 `repository_dispatch`。`workflow_run` 与更新清单的 `workflow_run` 相互独立，官网失败不会阻塞已完成的 feed。Release 由 `GITHUB_TOKEN` 创建时不会触发普通 `release` 工作流，因此这里也不依赖 `release: published`。

需要两个 repository secrets：

| Secret | 用途 |
| --- | --- |
| `CLOUDFLARE_API_TOKEN` | 最小权限 token，仅需 Cloudflare Pages:Edit |
| `CLOUDFLARE_ACCOUNT_ID` | Cloudflare 账号 ID |

凭据只放 GitHub Actions Secrets，不写进仓库、文档、日志或前端产物。继续使用现有 Direct Upload 项目，
不要新建项目或改成 Git 集成。

## 发布与回滚

- 正常发布：`main` 的官网改动（当前 `VERSION` 已公开）或 `Hongshu release` 成功后，工作流自动部署；
- 回滚：Cloudflare Pages 项目 → Deployments 选择上一个成功部署恢复；
- 首次部署完成后在部署记录里补记 deployment ID，并以它作为回滚点；
- 域名变更：修改 DNS 前记录原值；当前是 proxied CNAME `hongshu.igng.net` → `hongshu-website.pages.dev`，
  改动必须同步 Pages 自定义域名。

## 搜索收录与发现

- `website/site/robots.txt` 指向 `https://hongshu.igng.net/sitemap.xml`；`sitemap.xml` 目前只有首页，
  新增页面时同步更新。
- 新域名尚未在 Bing Webmaster Tools / Google Search Console 单独验证；需要时按现有 `*.igng.net`
  站点的做法补验证记录。

## 历史

- 2026-10-25：创建 Cloudflare Pages 项目 `hongshu-website`，绑定 `hongshu.igng.net`；站点代码并入产品仓库
  `website/`，旧的 `hongshu-website` 仓库归档。
