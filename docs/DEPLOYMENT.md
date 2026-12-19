# 部署与恢复

需要 Docker Engine + Compose v2、Linux 本地磁盘。推荐 HTTPS 域名与反向代理；也支持显式配置外部 HTTP。
不要把 MySQL 数据卷放 SMB/CIFS/NFS：文件锁/刷盘语义会破坏可靠性。Compose 默认只绑定宿主 `127.0.0.1:18473`，转发到容器 `8080`；可通过 `PORT` 覆盖宿主端口。
版本及 Release 状态以根目录 `VERSION` 和 GitHub Release 页面为准；alpha/beta/rc 均为预发布版本，不是稳定版。

```bash
HONGSHU_VERSION=0.2.0-alpha.23 PUBLIC_URL=https://sms.example.com VAPID_SUBJECT=mailto:you@example.com bash scripts/init-deployment.sh
docker compose up -d
curl --fail http://127.0.0.1:18473/healthz
docker compose ps
```

初始化脚本会安全提示输入一次中枢密码，也可通过受保护的环境变量 `HONGSHU_PASSWORD` 提供；弱密码允许，但不能为空。它先在同目录创建 0600 临时配置，只有镜像拉取、VAPID 生成和 Compose 校验全部成功后才原子发布 `.env`；中途失败或并发初始化都不会留下半成品/覆盖既有凭据。密码保存在权限为 0600 的 `.env`，不要粘贴到日志/issue。Web 登录只需这个密码，无用户名；每次新浏览器登录创建一个管理员设备会话。退出或撤销最后一个管理员后仍可用中枢密码重新登录。发布镜像默认构建 `linux/amd64` 与 `linux/arm64`，部署端选择固定版本后由容器运行时选择本机架构。

已有部署升级时，在现有 `.env` 中添加 `HONGSHU_PASSWORD`，再重建 hub：`docker compose up -d --force-recreate hub`。原有短信、Android token 和设备记录不变；已登录浏览器的会话不会因更改配置密码而自动撤销，需要在设备页单独撤销旧 Web 会话。

## 外部/共享 MySQL

默认 Compose 仍启动内置 MySQL。若已有共享 MySQL，可只启动 hub：

```bash
HONGSHU_VERSION=0.2.0-alpha.23 \
HONGSHU_DB_MODE=external \
HONGSHU_DATABASE_URL='mysql://hongshu:change-me@mysql.example:3306/hongshu?tls=true' \
HONGSHU_PASSWORD='...' \
bash scripts/init-deployment.sh
docker compose -f compose.external.yml up -d
```

数据库必须先以 `utf8mb4` / `utf8mb4_bin` 创建，并给 hub 一个独立 schema。共享 MySQL 建议用
DDL 账号执行一次 `hongshu migrate`，运行时账号只保留 DML 权限并设置 `HONGSHU_MIGRATE=check`。
完整 URL 参数、授权、TLS、连接池、备份和故障排查见 [数据库与缓存部署](DATABASE.md)。

外部模式的 `backup` 不随 `compose.external.yml` 启动。需要本仓库的一致性 dump 时，可在 `.env` 另行设置
`BACKUP_MYSQL_HOST/BACKUP_MYSQL_PORT/BACKUP_MYSQL_USER/BACKUP_MYSQL_DATABASE/BACKUP_MYSQL_PWD`
（可选 `BACKUP_MYSQL_SSL_MODE=VERIFY_IDENTITY` 并自行挂载 CA），启动独立单元：

```bash
docker compose -f compose.external.yml -f compose.external-backup.yml up -d backup
```

它不会复用或解析 hub 的 DSN，也不依赖 hub/db 容器健康；可使用托管快照替代。内置与外部单元共用
`scripts/backup.sh`，因此 retention、deadline 和 last-success 健康合同一致。

## 可选 Redis

单 hub 不需要 Redis。多中枢副本共享同一 schema、或希望共享未读缓存/跨实例变更提示时，设置
`HONGSHU_REDIS_URL`（以及共用一个 Redis 时的 `HONGSHU_REDIS_PREFIX`）。Redis 故障只会回退到
进程内缓存和数据库轮询，不会阻塞短信写入；短信正文、号码、联系人和 token 不会写入 Redis。
细节见 [数据库与缓存部署](DATABASE.md#可选-redis)。

## 外部 HTTP（明文）

仅在你接受明文传输风险时启用。示例将端口发布到所有宿主网卡；仍需自行配置路由器端口转发与防火墙：

```bash
HONGSHU_VERSION=0.2.0-alpha.23 PUBLIC_URL=http://sms.example.com:18473 BIND_ADDRESS=0.0.0.0 PORT=18473 bash scripts/init-deployment.sh
docker compose up -d
curl --fail http://127.0.0.1:18473/healthz
```

`PUBLIC_URL` 必须与浏览器/Android 实际访问的 scheme、主机和端口完全一致。HTTP 会明文传输登录密码、会话凭据、短信正文和 API 数据，链路上的人可以窃听或篡改；弱密码也更容易被猜中。优先使用 HTTPS 或 VPN，不要把 MySQL 3306 暴露到外网。Web Push、Service Worker 与可安装离线应用在公网 HTTP 下不可用。

Android 连接时填写设备名称并保存；连接后也可在中枢设置保存改名。配置 SIM1/SIM2 号码并保存，
或切换自动模式核对匹配后保存。开启“同步本机短信”并授予 RECEIVE_SMS/READ_SMS 后，
全部可读取的历史短信自动分批同步到中枢，断网或重启自动续传，无需手动导入。
自动 SIM 模式会跟踪换卡/号码变化；运营商不提供号码时显示未识别，可切回手动模式。
普通查看设备不需要短信权限。Android 构建见 android/README.md。

## 反向代理示例

Nginx（证书自行提供）：

```nginx
# 在 http {} 内按原始客户端限制昂贵登录，不影响已有会话。
limit_req_zone $binary_remote_addr zone=hongshu_login:10m rate=10r/m;
map $http_upgrade $hongshu_connection {
    default upgrade;
    '' '';
}
upstream hongshu_hub {
    server 127.0.0.1:18473;
    keepalive 16;
}
server {
    listen 443 ssl;
    server_name sms.example.com;
    ssl_certificate /etc/letsencrypt/live/sms.example.com/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/sms.example.com/privkey.pem;
    client_max_body_size 1m;
    location = /api/login {
        limit_req zone=hongshu_login burst=5 nodelay;
        limit_req_status 429;
        proxy_pass http://hongshu_hub;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $remote_addr;
        access_log off;
    }
    location / {
        proxy_pass http://hongshu_hub;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        # 覆盖，不追加不可信客户端提交的值。
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection $hongshu_connection;
        proxy_read_timeout 90s;
        # Do not log SMS bodies, authorization, credentials or query searches.
        access_log off;
    }
}
```

HTTPS 反向代理必须设置 `PUBLIC_URL=https://实际域名`，不能保留 HTTP 默认值；这确保 Secure cookie 与 HSTS。
HTTP 局域网访问仍支持自适应 Host。保持默认 `BIND_ADDRESS=127.0.0.1`，代理在别机时用防火墙限制入口。
`TRUSTED_PROXY_CIDRS` 只填写中枢实际看到的代理 peer 的精确 IP `/32` 或 `/128`，不得填所有地址；
Docker 桥接时该地址可能是网关，可由隔离环境的网络配置核对。代理必须覆盖 X-Forwarded-For。
未配置时转发头一律不作为客户端身份，因此代理后的请求会共用 peer 限速桶。
示例已为 `/api/login` 配置独立限速，不影响 WS 和已有身份读取。
公共 `/assets/<hash>-...` 响应可以按源站 immutable 策略缓存；HTML、SW 需校验更新。
不得将 `/api/`、携带敏感内容的错误响应或搜索响应设为公共缓存，不开启全站 Cache Everything。
生产构建提供静态 gzip 文件，源站按 Accept-Encoding 协商；CF 已压缩时不重复压缩。
不要公开 MySQL 3306。中枢另有全局最多两个并发密码哈希，繁忙返回 503。

## iOS 查看身份与升级

本次无需数据库迁移。所有提供 API 的实例升级后再允许 iOS 登录。旧版本缺少 iOS 路由限制，
回滚前须通过 Web 管理员撤销全部 iOS 查看设备，确认没有旧实例或滞留连接，避免旧令牌获得额外权限。
恢复备份也要检查是否恢复了旧会话。原生仅接受可信 HTTPS 根地址。搜索词经 URL 查询参数发送，
反向代理和访问日志应隐藏查询串。主屏幕 Web App 需要单独登录（管理员），退出原生应用不会撤销 Web 身份。

## Web Push 上线检查

**升级将默认关闭所有浏览器的详细通知。** `HONGSHU_PUSH_PREVIEW_MODE=generic` 仅投递通用提醒。
如必须保留原有预览，显式配置 `detailed` 并重启所有实例。该模式可能向锁屏、通知历史、操作和打开的 URL 暴露
联系人、号码、正文、验证码和未读数。其他非空配置值会阻止启动。

仅当所有 API、Push 和 AI 实例统一为新版 generic、客户端已更新页面及 Service Worker，并完成下面检查后，
才可把主屏幕 Web App 当作隐私提醒。单次 `/api/me.push_preview_mode` 只反映响应实例，无法证明整个部署已切换。
升级前关闭旧订阅并在浏览器取消订阅或撤销设备，清除旧通知和角标。服务商已接受的详细消息仍可能在原 TTL
（最长 24 小时）内送达。等待该窗口结束，逐个重新登录并订阅。降级到旧版前再次停用提醒，完成旧订阅清理。

Web Push 需要 HTTPS、浏览器支持、用户授权，以及服务器能访问公开 HTTPS Push 服务（如 `*.push.apple.com`、
`fcm.googleapis.com`）；在线 WS 失效仍周期补齐。上线前逐项核对：

1. `.env` 同时有 `VAPID_PUBLIC_KEY`、`VAPID_PRIVATE_KEY` 和真实的 `VAPID_SUBJECT`（例如 `mailto:you@example.com`）。
   旧部署缺少密钥时，用 `docker compose run --rm --no-deps --entrypoint /vapid hub` 生成一次并追加到 `.env`，
   确认文件中只有一组 VAPID 键（旧的空键先删除），再重启 hub；已有订阅后不要随意轮换，否则浏览器需要重新订阅。
   VAPID 私钥必须随备份一起加密保存。
2. `PUBLIC_URL` 使用实际 HTTPS origin；HTTP 下没有 Service Worker/Push API。反向代理不得改写 Host/Origin 到不一致的值。
3. `curl -s https://实际域名/healthz` 的 `push.enabled` 为 true；`last_success` 只有在真实投递成功后才推进，
   200 不代表端到端健康。
4. `curl -I https://实际域名/manifest.webmanifest` 返回 `application/manifest+json`；否则 iOS 可能无法把它识别为
   主屏幕 Web App。服务端已显式注册该 MIME，自建代理不要覆盖。manifest 必须包含不透明的
   `1024x1024` full-bleed maskable 图标（`icon-maskable-1024.png`）；macOS Safari 用它生成程序坞/启动台图标，
   只有 512px 时会退回系统首字母占位图。升级后需删除旧网页 App 并重新“添加到程序坞”，系统才会重建图标缓存。
5. iOS/iPadOS 16.4+ 必须用 Safari 分享菜单“添加到主屏幕”，再从主屏幕图标打开并授权；Safari 标签页没有后台推送。
   Android Chrome/Edge 需要通知权限（Android 13+），无 Google Play 服务/FCM 的国产 ROM 不保证。
6. 设置页测试通知成功只表示服务商接受。确认锁屏及通知中心实际收到，点击打开 PWA。
   再用合成入站短信及验证码走真实队列，检查 generic 模式下无正文、号码、验证码、未读数或带参数的 URL。
   验证历史、发出、已读和来源设备静默，AI 后续识别不重复投递，超过五分钟不再重试。

## 备份

backup 服务每天一次一致性 mysqldump，文件在 `runtime-data/backups/`。每轮默认最多运行 3600 秒
（`BACKUP_TIMEOUT`），失败/超时会原子更新 `last-failure` 并保留 `.partial` 供隔离排查；只有 dump、压缩、
`gzip -t` 和原子改名全部成功才更新 `last-success`。容器 healthcheck 按
`BACKUP_INTERVAL + BACKUP_TIMEOUT + BACKUP_HEALTH_GRACE` 判断成功时间是否超龄，不能只看进程仍在循环。判断逻辑在随包交付的 `scripts/backup-healthcheck.sh`，可在宿主手动执行排障；`scripts/backup-healthcheck.sh` 只读 `last-success`，不会触发新的备份。
默认保留 30 天且最多 60 个成功 dump（`BACKUP_RETENTION_DAYS` / `BACKUP_MAX_FILES`），只清理本服务
命名空间内的普通文件；应按实际库大小和异地副本容量设置预算。日志由 Compose 限制为 3 × 10 MiB。
同时备份 `.env`（含 VAPID 私钥）至加密的异地存储；短信 dump 和身份 token_hash 仍属敏感数据。
磁盘空间需要监控；备份 unhealthy 或日志失败必须处理。定期 `gzip -t`，在隔离数据库实际恢复并核对消息数量、
最高 ID、schema_migrations、设备授权/撤销状态。只检查压缩文件不是完整恢复演练。

恢复不是升级脚本的一部分。**恢复前记录现行库的 epoch（PRE_RESTORE_EPOCH）并保存在不会随数据库回档的记录中**。
无法确定现行代次时先停止恢复，不能把备份里的值当作现行值。停止中枢与 backup，保留当前卷快照/逻辑备份，再将**明确指定的备份**
导入新建的空数据库（不要把 dump 直接覆盖生产）：

```bash
# In an isolated restore deployment with a NEW mysql-data volume:
docker compose up -d db
gzip -dc /secure-backups/hongshu-TIMESTAMP.sql.gz | docker compose exec -T db sh -c 'MYSQL_PWD="$MYSQL_PASSWORD" mysql -u hongshu hongshu'
# 不要启动 hub；先完成下面的 epoch 步骤。
```

客户端本地游标可能高于恢复后的数据库最高 ID，短信 ID 也会被重用。导入备份后、启动中枢前，
设置为高于**恢复前现行代次与备份代次**的值，避免重复恢复同一备份再次产生相同 epoch；普通升级不改变它：

```bash
restored_epoch=$(docker compose exec -T db sh -c 'MYSQL_PWD="$MYSQL_PASSWORD" mysql -N -s -u hongshu hongshu -e "SELECT epoch FROM sync_clock WHERE id=1"')
new_epoch=$(bash scripts/next-restore-epoch.sh "${PRE_RESTORE_EPOCH:?record the live epoch before restore}" "$restored_epoch")
docker compose exec -T db sh -c 'MYSQL_PWD="$MYSQL_PASSWORD" mysql -u hongshu hongshu -e "UPDATE sync_clock SET epoch='"$new_epoch"' WHERE id=1"'
# 持久记录 new_epoch，再启动服务。
docker compose up -d hub backup
curl --fail http://127.0.0.1:18473/healthz
```

Android 和已打开的 Web 下次同步会丢掉已同步缓存并从 0 重拉，未上传短信保留。不要为此清除应用数据。
只要执行过数据库恢复就使用新代次，不根据当前 head 是否已经追上旧游标决定是否更改。
最佳做法仍是保留增量/binlog并控制恢复点，而不是回到一个会重用 ID 的旧库。

## 升级与回滚

切换版本前检查 [iOS 设备会话](#ios-查看身份与升级) 与 [Web Push 预览](#web-push-上线检查)。升级默认改为通用提醒，回滚旧版前必须撤销 iOS 会话。

中枢部署必须选择已发布的固定镜像版本；alpha/beta/rc 没有 latest。用户不需要基于 main 构建。

升级步骤：
1. 停机前做好数据备份；
2. 在 `.env` 中指定目标已发布版本号（例如 `HONGSHU_VERSION=0.2.0-alpha.23`），不自动选择 latest；
3. 若使用外部/共享库且运行时账号无 DDL 权限，先用迁移账号执行 `hongshu migrate`，并保持
   `HONGSHU_MIGRATE=check`；不要用旧 hub 连接已经升级的 schema。
4. 拉取新镜像并重启 hub 服务：
   ```bash
   docker compose pull hub
   docker compose up -d hub
   ```
5. 检查 healthz、schema_migrations 和客户端同步状态。

迁移以 checksum + dirty 标记审计，部分 DDL 失败会阻止启动，不能直接清除 dirty 继续。
已有部署会依次应用新增迁移。`002` 给推送任务加租约，`003` 给同步时钟加 epoch，默认都是兼容值。
`005` 创建并回填会话摘要，保留全部消息；首次升级需为全历史回填预留时间和磁盘。该迁移失败仍受 dirty 审计阻止启动。
旧服务可忽略摘要表；重新升级时若摘要检查点落后于提交时钟，中枢会在监听之前持锁重建，
不会把旧服务未维护的摘要当作最新状态。down.sql 仅删除可重建摘要和检查点，不删除 messages。
`012` 增加可重建的元数据失效时钟，不删除业务数据。回滚旧服务可保留该表；只有停用依赖新接口的服务后，才可在已备份的隔离环境手工执行 down。新旧写服务不得混合运行，否则旧服务不会维护新修订。
Android 本地 v15 增加会话摘要和展示预览标记，保留队列、采集证据和可靠游标；旧 APK 不能直接打开新版数据库，不能以清除应用数据作为常规回滚办法。
down.sql 会销毁对应列或全部表，仅能在已确认的测试环境手工使用。
应用回滚只能在 schema 兼容时退回旧版本镜像标签（修改 `.env` 中的 `HONGSHU_VERSION` 并重新 `docker compose up -d hub`）；不兼容时恢复已验证的新卷备份，不能盲目执行 down.sql。
保留数据库与授权信息，`docker compose down` 不加 `-v`；删除数据卷不是升级/回滚步骤。

### 旧版异常会话已读水位

旧版已读接口可能接受不存在或属于其他发件人的消息 ID；升级后的输入校验不会自动改写这些存量水位。
可先只读检查异常数量（不输出号码或短信）：

```sql
SELECT COUNT(*) AS invalid_read_watermarks
FROM conversation_reads cr LEFT JOIN messages m
  ON m.id=cr.last_read_message_id AND m.sender=cr.sender
WHERE cr.last_read_message_id<>0 AND m.id IS NULL;
```

结果为 0 时无需执行修复。有异常时，先将所有运行中的中枢实例（包括临时 `compose run` 启动的实例）
升级到已修复版本并备份数据库，再由部署者显式执行部署包中的修复脚本：

```bash
docker compose exec -T db sh -c 'MYSQL_PWD="$MYSQL_PASSWORD" mysql -u hongshu hongshu' < scripts/repair-read-watermarks.sql
```

脚本仅将无效会话水位重置为 0，并通知在线客户端重新观察；保留有效水位、全局水位及所有短信。
旧水位原本想表达的已读范围无法还原，部分历史非导入短信可能重新显示未读，用户可重新标读。
脚本不随启动或数据库迁移自动执行；回滚该次修复需使用执行前备份中的对应水位记录。
不要给 mysql 添加 `--force`；SQL 错误应中止执行并回滚未提交事务。执行后重复上述只读查询，
确认异常数量为 0，再检查各客户端刷新和新消息未读计数；重复运行无异常的脚本不会推进已读修订。

## 本地开发

Go 1.24+；`HONGSHU_DATABASE_URL`（推荐）或 `MYSQL_DSN`、非空 `HONGSHU_PASSWORD`、可选 VAPID，`PUBLIC_URL=http://localhost:8080`。直接运行 Go 服务时默认监听 8080；Docker Compose 的宿主默认端口为 18473。外部库和 Redis 的可选配置见 [数据库与缓存部署](DATABASE.md)。
从 server 执行 `go run .`；支持 HTTP 的本地 Web 与 Android 联调。
`WEB_DIR` 默认 ../web，`MIGRATIONS_DIR` 默认 ../db/migrations。
生产镜像使用非 root / 只读根文件系统。数据库和备份未做端到端加密，请启用宿主磁盘与备份加密。
## 可选 AI 短信分类配置

升级不会自动启用 AI。Web 管理员在设置中选择 AI 协议，并填写对应的完整接口地址、模型及可选 API 密钥，
再明确勾选历史与新增短信（包括验证码正文）分析说明后开启。
AI 开启后验证码短信也进入队列，AI 以 `otp` 类别复核分组并提取验证码；验证码类短信中的数字不脱敏，
链接和邮箱仍脱敏，脱敏不能保证匿名。无需 AI 的部署不需要增加任何密钥，验证码规则提取始终可用。

保存 API 密钥前，在未跟踪的部署 `.env` 中设置 `HONGSHU_AI_SECRET`：用
`openssl rand -base64 32` 在自己的终端生成，勿提交或贴到日志/对话中。
该值用于 AES-GCM 加密数据库里的 API 密钥，必须与数据库备份一同安全保管；
丢失后需重新输入 AI API 密钥，不能用新的随机值解密旧数据。

默认只允许公网 HTTPS。使用 Ollama 等本地兼容服务时，将精确主机名加入
`HONGSHU_AI_ALLOWED_HOSTS`（逗号分隔、不支持通配符），才可访问其内网地址或使用 HTTP。
容器中的 localhost 指容器自身，不是宿主。白名单授予该主机内网访问能力，只填可信模型服务。
接口不跟随跳转，不接受 URL 用户凭据、查询参数或片段；API key 必须放专门的密钥字段。

先保存关闭状态的配置，再点击“测试连接（仅合成文本）”；检查成功后开启。
每分钟/每日额度含失败尝试和连接测试，UTC 零点重置每日额度；额度不等于精确货币预算。
鉴权/配置/限流异常会暂停，修正配置后取消暂停或使用“恢复队列并重试失败项”。
每批重试最多 100 条，不会自动重复调用已完成或人工纠正的消息。
模型不保证分类或反诈准确，垃圾不自动删除；脱敏也不能保证匿名。
回滚与数据库迁移说明见 [MESSAGE_GROUPING.md](MESSAGE_GROUPING.md)。
