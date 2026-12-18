# LoongArch64 actions-runner 构建说明

本目录承载 LoongArch 版 `actions-runner` 的构建逻辑：以上游 `actions/runner` 的
tag 为基线，叠加一组与 ABI 无关的补丁，再用每个 ABI 自己的配置（SDK / Node.js /
容器镜像）打包。

目标：上游发新版本时，只改配置、重跑 workflow，不再手工 `sed` + `wget` + 两台
机器分别打包。

## 目录结构

```
.github/loongarch/
  abi1.0.env                 # ABI1.0（Loongnix 8.x）参数
  abi2.0.env                 # ABI2.0（Loongnix 23.x）参数
  patches/                   # 与 ABI 无关的源码补丁，按顺序 apply
    0001-constants-architecture.patch
    0002-defineconstants.patch
    0003-runtime-identifiers.patch
    0004-devsh.patch
    0005-externals-node.patch
    0006-dirproj-commit.patch
  build.sh                   # 唯一的构建入口（本地 / CI 共用）
  run-in-container.sh        # 在对应 ABI 的 docker 镜像里跑 build.sh
  release.sh                 # 建 tag + 建 release + 上传资产
.github/workflows/loongarch.yml
```

补丁只负责「让 upstream 认识 linux-loongarch64」；ABI 之间的差异全部在
`abiX.env` 里，因此两个 ABI 的源码树完全相同 —— 这也是发布时「一个 tag 带两个
资产」的前提。

## ABI 配置

| 项目 | abi1.0 | abi2.0 |
|---|---|---|
| 容器镜像 | `cr.loongnix.cn/loongson/loongnix-server:8.4` | `lcr.loongnix.cn/loongnix-server/loongnix-server:23.3` |
| .NET SDK | 8.0.134（LoongArch 无 8.0.4xx） | 8.0.134 |
| SDK 来源 | 内网 ftp 转存到 release asset | `github.com/loongson/dotnet` 转存 |
| Node 24 | 24.22.3（龙芯官方 mirror） | 24.24.0（unofficial-builds） |

### 关于 Node.js（actions/runner 2.339+）

上游 actions/runner 2.339 起移除了自带的 node20（`externals/node20`），所有 JS
action 与 runner 内部操作（`hashFiles()`、`./run.sh --check` 等）固定使用
`externals/node24` 里的 node24。因此本仓库也只打包 node24：

| ABI | node24 来源 | 版本 |
|---|---|---|
| abi1.0 | `https://ftp.loongnix.cn/nodejs/LoongArch/dist` | 24.22.3 |
| abi2.0 | `https://unofficial-builds.nodejs.org/download/release` | 24.24.0 |

ABI1.0 以前没有 node24，曾把 node22.16.0 放进 `externals/node24` 桥接；现在龙芯
已发布 ABI1.0 的 node24（以及 20.x / 22.x / 26.x 等版本，见
<https://www.loongnix.cn/zh/api/nodejs/>），`abi1.0.env` 已改用真正的 24.22.3。
升级 node 时只需要改 `abiX.env` 里的 `NODE24_VERSION`；可用版本以该页面为准。

### SDK 资产准备（一次性）

两个 ABI 的 8.0.134 SDK 是不同二进制，已经分别放在
`chenguohui/dotnet-loongarch` 的 release 里：

| ABI | release tag | asset |
|---|---|---|
| abi1.0 | `v8.0.134-abi1.0` | `dotnet-sdk-8.0.134-linux-loongarch64.tar.gz` |
| abi2.0 | `v8.0.134-abi2.0` | `dotnet-sdk-8.0.134-linux-loongarch64.tar.gz` |

`abiX.env` 的 `SDK_URL` 已指向这两个地址，`SDK_SHA256` 与 GitHub 返回的 asset
digest 一致（da832b08… / b8587965…）。因为两个 release 的文件名相同，build.sh
会把 tarball 缓存成 `assets/<abi>-<文件名>`，避免互相覆盖。

## 本地构建

在 LoongArch 物理机上（或用 `run-in-container.sh`）：

```bash
# ABI2.0，直接在当前物理机上构建
./.github/loongarch/build.sh --abi abi2.0 --version 2.338.2

# ABI1.0，必须在 lns8 环境里构建
CACHE_DIR=$PWD/.cache-loongarch \
  ./.github/loongarch/run-in-container.sh --abi abi1.0 --version 2.338.2
```

产物在 `<cache>/out/`：

```
actions-runner-linux-loongarch64-2.338.2-abi2.0.tar.gz
actions-runner-linux-loongarch64-2.338.2-abi2.0.tar.gz.sha256
actions-runner-linux-loongarch64-2.338.2-abi2.0.tar.gz.provenance.txt
```

`provenance.txt` 记录了 upstream tag、SDK 版本与 sha256、node 版本、镜像、
补丁集 hash，用于复核和回滚。

缓存目录（默认 `~/.cache/actions-runner-loongarch`，可用 `CACHE_DIR` 覆盖）：

```
dotnetsdk/<abi>/<sdk version>/  # 解压好的 SDK，含 dev.sh 需要的 .<version> marker
                             # （两个 ABI 的 8.0.134 是不同二进制，按 ABI 分目录）
downloads/netcore2x/...      # externals.sh 的下载缓存
nuget/                       # NUGET_PACKAGES
assets/                      # SDK tarball
out/                         # 产物
work/<abi>-<version>/        # 临时源码树（默认构建后删除，--keep 保留）
```

### Builder 镜像（可选）

lns8 的部分 dnf repo 经常不可达，每次构建都装一遍依赖也慢。可以预装好依赖后做成
镜像：

```bash
docker run --name bld-abi1 cr.loongnix.cn/loongson/loongnix-server:8.4 \
  bash -c 'dnf -y install --setopt=skip_if_unavailable=1 \
    git tar patch findutils which libicu ca-certificates glibc-langpack-en'
docker commit bld-abi1 loongarch-builder:abi1.0

BUILDER_IMAGE=loongarch-builder:abi1.0 \
  ./.github/loongarch/run-in-container.sh --abi abi1.0
```

设置 `BUILDER_IMAGE` 后 wrapper 会跳过 dnf。CI 里没有这层 wrapper，runner 容器
本身就要预装上述依赖。

## 自托管 runner 部署

两个 runner 都跑在对应 ABI 的容器里，workflow 的 job 直接在这个容器内执行，
所以容器本身要具备构建依赖。

### 1. 取注册 token

网页：仓库 Settings → Actions → Runners → New self-hosted runner，页面会给出
`--token`。或者用 API（token 只能用一次、有效期 1 小时）：

```bash
PAT=ghp_xxx   # classic PAT 需要 repo scope；fine-grained 需要 Administration: read/write
curl -fsS -X POST -H "Authorization: Bearer $PAT" \
  https://api.github.com/repos/chenguohui/runner/actions/runners/registration-token \
  | jq -r .token
```

### 2. 起容器

```bash
# ABI2.0
./.github/loongarch/runner/setup-runner.sh \
  --abi abi2.0 --token <TOKEN>

# ABI1.0（复用已装好依赖的 builder 镜像，省一次 dnf）
BUILDER_IMAGE=loongarch-builder:abi1.0 \
  ./.github/loongarch/runner/setup-runner.sh --abi abi1.0 --token <TOKEN>
```

脚本做三件事：把「ABI 基础镜像 + 构建依赖 + runner 包 + entrypoint」做成
`loongarch-runner:<abi>`；用 `--restart=always` 起容器；首启时用 token 注册
（`--disableupdate`，之后 `.runner` 存在就不再注册）。

默认 label：`linux,loongarch64,<abi>`，与 workflow 的
`runs-on: [self-hosted, linux, loongarch64, abiX]` 对应；默认名
`loongarch-<abi>`，可用 `--name/--labels` 覆盖。

### 3. 挂载

| 宿主机路径 | 容器路径 | 用途 |
|---|---|---|
| `/srv/loongarch-cache` | 同路径 | 本机的 SDK/node/nuget 缓存，build.sh 产物写在 `$CACHE/out`；产物随后通过 GitHub artifact 交给 release job，不需要跨机器共享这个目录 |
| `/srv/loongarch-runner/<abi>/_work` | `/home/runner/_work` | job 工作区，持久化，避免每次重新 clone |
| `/srv/loongarch-runner/<abi>/_diag` | `/home/runner/_diag` | runner 诊断日志 |

工作流侧用仓库变量 `LOONGARCH_CACHE_DIR` 指定缓存路径（默认
`/srv/loongarch-cache`），必须和挂载路径一致。代理通过
`http_proxy/https_proxy/no_proxy` 环境变量传入容器；`no_proxy` 要包含
`*.loongnix.cn,10.140.*`。

等价的手工命令（不想用脚本时）：

```bash
docker run -d --name loongarch-abi2 --restart=always \
  -v /srv/loongarch-cache:/srv/loongarch-cache \
  -v /srv/loongarch-runner/abi2.0/_work:/home/runner/_work \
  -v /srv/loongarch-runner/abi2.0/_diag:/home/runner/_diag \
  -e http_proxy -e https_proxy -e no_proxy \
  -e RUNNER_ALLOW_RUNASROOT=1 \
  -e RUNNER_URL=https://github.com/chenguohui/runner \
  -e RUNNER_TOKEN=<TOKEN> -e RUNNER_NAME=loongarch-abi2 \
  -e RUNNER_LABELS=linux,loongarch64,abi2.0 \
  loongarch-runner:abi2.0 /home/runner-entrypoint.sh
```

容器以 root 运行，必须设置 `RUNNER_ALLOW_RUNASROOT=1`（entrypoint 已内置）。
换 token / 重建容器时用 `--recreate`。

## 在 lns8 物理机上原生部署 abi1.0 runner

lns23 上跑 lns8 容器不稳定（worker 会随机崩、取消后卡死），可以直接把 abi1.0
runner 装在 lns8 物理机上。构建产物不再依赖共享缓存，而是走 GitHub artifact
（workflow 已改成 upload/download-artifact）。

**1. 依赖**（lns8 是 dnf）：

```bash
sudo dnf install -y git curl tar patch which libicu libatomic glibc-langpack-en
```

**2. 缓存目录**（和 lns23 上同名即可，两台机器各存各的）：

```bash
sudo mkdir -p /srv/loongarch-cache
sudo chown -R "$USER":"$USER" /srv/loongarch-cache
```

**3. 取 runner 包**（从 lns23 上拷当前最新 abi1.0 包）：

```bash
scp chenguohui@<lns23-host>:/srv/loongarch-cache/out/actions-runner-linux-loongarch64-<version>-abi1.0.tar.gz ~/
mkdir -p ~/actions-runner-abi1
tar xzf ~/actions-runner-linux-loongarch64-<version>-abi1.0.tar.gz -C ~/actions-runner-abi1
```

**4. 注册**（token 获取方式见上一节）：

```bash
cd ~/actions-runner-abi1
./config.sh --url https://github.com/chenguohui/runner --token <TOKEN> \
  --name loongarch-abi1.0 --labels linux,loongarch64,abi1.0 \
  --work _work --disableupdate --unattended --replace
```

`--replace` 会顶掉同名 runner（也就是旧容器里那个）。记得在 lns23 上
`docker rm -f loongarch-abi1.0`，否则旧容器会一直 Conflict 重连。

**5. 代理写进 `.env`**（runner 启动时会 source 它，job 里的 curl/git/nuget 都用：

```bash
cat > .env <<'EOF'
http_proxy=http://<proxy>:7890
https_proxy=http://<proxy>:7890
HTTP_PROXY=http://<proxy>:7890
HTTPS_PROXY=http://<proxy>:7890
no_proxy=localhost,127.0.0.1,10.140.*.*,192.168.*,*.local,*.loongnix.cn,loongnix.cn,nuget.loongnix.cn,lnuget.loongnix.cn
NO_PROXY=localhost,127.0.0.1,10.140.*.*,192.168.*,*.local,*.loongnix.cn,loongnix.cn,nuget.loongnix.cn,lnuget.loongnix.cn
EOF
```

**6. 前台试跑**，看到 `Listening for Jobs` 后 Ctrl-C：

```bash
./run.sh
```

**7. 装成 systemd 服务**（开机自启、崩溃自动拉起）：

```bash
sudo ./svc.sh install "$USER"
sudo ./svc.sh start
sudo ./svc.sh status
```

建议顺便放开 fd 上限：

```bash
sudo mkdir -p /etc/systemd/system/actions.runner.chenguohui-runner.loongarch-abi1.0.service.d
printf '[Service]\nLimitNOFILE=65535\n' | sudo tee /etc/systemd/system/actions.runner.chenguohui-runner.loongarch-abi1.0.service.d/override.conf
sudo systemctl daemon-reload && sudo ./svc.sh stop && sudo ./svc.sh start
```

**8. 预热缓存（可选）**：lns8 第一次构建要下 SDK/node，并 restore ~2G NuGet 包。
局域网内可以直接从 lns23 拷：

```bash
rsync -a chenguohui@<lns23-host>:/srv/loongarch-cache/{assets,downloads,dotnetsdk,nuget}/ /srv/loongarch-cache/
```

## 升级 runner 到最新发布版

runner 是 `--disableupdate` 注册的，不会自更新；发布新的 LoongArch 包之后要手工滚一次。
用 `runner/upgrade-runner.sh`：

```bash
# ABI2.0：lns23 上的容器（在仓库里执行）
./.github/loongarch/runner/upgrade-runner.sh --abi abi2.0 --mode docker \
  --container loongarch-abi2.0

# ABI1.0：lns8 上的原生安装（systemd）
./.github/loongarch/runner/upgrade-runner.sh --abi abi1.0 --mode native \
  --dir ~/actions-runner-abi1 --proxy http://<proxy>:7890
```

lns8 上没有仓库检出时，直接把脚本拷过去跑：

```bash
scp .github/loongarch/runner/upgrade-runner.sh chenguohui@<lns8-ip>:/tmp/
ssh -t chenguohui@<lns8-ip> \
  'bash /tmp/upgrade-runner.sh --abi abi1.0 --mode native --dir ~/actions-runner-abi1 --proxy http://<proxy>:7890'
```

- 不带 `--version` 时取最新的 `v*-loongarch64` release（走 GitHub API，限流时显式指定，
  例如 `--version 2.338.2`）；
- `--check` 只比对当前/目标版本，不动服务；已是最新时默认什么都不做，`--force` 强制重装；
- 包从 release 下载并校验 `.sha256`，缓存在 `/srv/loongarch-cache/assets`（`--cache` 可改）；
- 升级前把 `.runner` / `.credentials*` / `.env` / `.path` / `.service` 备份到
  `<cache>/runner-backup/<tag>-<abi>-<时间戳>/`；包本身不含这些文件，注册信息不会丢；
- 解包覆盖后会删掉新包已不再包含的 `externals/*` 子目录（例如 2.339 移除了
  `externals/node20`），避免旧组件残留；`_work` / `_diag` 与注册文件不受影响；
- native 模式走 runner 自带的 `svc.sh stop/start`（要 sudo，`--no-sudo` 可关）；docker
  模式是 `docker stop` → 宿主机解包 → `docker cp` → `docker start`（运行中覆盖可执行
  文件会报 ETXTBSY，所以必须停容器）；
- 重启后日志里出现 `A session for this runner already exists ... Conflict. Retrying` 是
  旧会话还没过期，通常 2–3 分钟内自己恢复成 `Listening for Jobs`，属正常现象；
- 脚本结束会打印新版本，对不上会报错并给出备份路径。

回滚：把备份目录里的文件拷回 runner 目录，再用 `<cache>/assets/` 里的旧版本包覆盖一次
（旧包只要没被删就一直在那）。

## CI 前置条件

1. **两个自托管 runner**，分别跑在 ABI 容器里，label 至少要包含：

   ```
   [self-hosted, linux, loongarch64, abi1.0]
   [self-hosted, linux, loongarch64, abi2.0]
   ```

   用 `config.sh --disableupdate` 注册。runner 自更新的下载地址会指向注册仓库的
   release，而 ABI 资产只在 `chenguohui/runner` 发布，自动更新会失败。

2. **缓存目录**：每台构建机各自持有一个 `/srv/loongarch-cache`（仓库变量
   `LOONGARCH_CACHE_DIR`），只做本机 SDK/node/nuget 缓存。build job 把产物写进
   `$CACHE/out`，再用 `upload-artifact` 上传；release job 跑在 GitHub 托管的
   `ubuntu-latest` 上，下载两个 artifact 后发布。因此 ABI1.0 和 ABI2.0 可以在
   不同机器上，甚至一台在物理机、一台在容器里。

3. **代理**：容器内没有网络配置，需要把 `http_proxy` / `https_proxy` /
   `no_proxy` 写进镜像的 `/etc/environment` 或 runner 的 `.env`。
   `no_proxy` 必须包含 `*.loongnix.cn,10.140.*`，否则内网 ftp / NuGet 会绕道。

4. **镜像里需要**：`git curl tar patch which libicu glibc-langpack-en`（`libicu` 缺失时 .NET SDK
   直接 abort；缺 `glibc-langpack-en` 时 MSBuild 捕获的 git 输出会混入 locale
   警告，导致 `BuildConstants.cs` 编译失败），release 所在的 runner 还需要 `jq`。`run-in-container.sh` 会
   `dnf install` 这些包；自托管 runner 的容器建议预热一次。

5. **仓库设置**：
   - Actions 已启用（fork 默认不启用）；
   - 默认分支上要有 `.github/workflows/loongarch.yml`，`workflow_dispatch` 才会
     出现；
   - 仓库 secret **`RELEASE_TOKEN`**：classic PAT（`repo` + `workflow`）或 fine-grained
     PAT（Contents read/write + Workflows read/write），release job 只用它推 tag，
     详见「发布规则」；
   - 可选：新建 environment `loongarch-release`；要人工审批就加 required
     reviewers，不想审批就留空（或者删掉 workflow 里的 `environment:` 行）；
   - **不要**给这个仓库加 `pull_request` 触发的自托管 job。

6. **Bootstrap**：build job 末尾的 `actions/upload-artifact` 是 JS action。当前
   runner（2.339+）自带 node24，可直接运行；不要再使用只带 node20/node22 的
   旧包来跑这个 workflow。

## 发布规则

- tag：`v<version>-loongarch64`，指向一个**快照 commit**：上游 `v<version>` 的树 +
  本目录 `patches/` 全部补丁，即产物实际编译的那棵树。快照 commit 的 parent 就是
  上游 commit，上游 commit / 补丁集 revision 同时记录在 tag message、release 说明和
  每个产物的 `.provenance.txt` 里；
- 推这个 tag 需要 **`workflow` 权限**：快照树里带着上游 `.github/workflows/*`，老版本
  的这些文件与默认分支不同，GitHub 不允许 `GITHUB_TOKEN`（GitHub App 身份，永远拿不到
  `workflow` scope）创建「树里修改了 workflow 文件」的 ref。因此 workflow 用
  `secrets.RELEASE_TOKEN`（classic PAT：`repo` + `workflow`；fine-grained：
  Contents + Workflows 都是 read/write）只做 tag push，其余 API 仍用 `GITHUB_TOKEN`；
  `RELEASE_TOKEN` 未配置时会退化成 `GITHUB_TOKEN`，此时只对「workflow 文件与默认分支
  恰好一致」的版本（如 2.338.x）能推成功；
- 一个 release 带两个 ABI 资产 + 各自的 `.sha256` / `.provenance.txt`；
- `publish` 默认 `true`、`draft` 默认 `false`（dispatch 后直接发布）；需要先看草稿时把 `draft` 改成 `true`；
- 若将来某个 ABI 必须改代码（补丁集不同），用
  `release.sh --tag-suffix -abi1.0` 单独发，两个 tag 分别对应各自快照。

## 升级 runbook

1. 每周一 03:00 UTC 的 `upstream-check` job 检查上游 tag，发现新版本会开
   issue（不自动构建）。
2. 手动触发 **LoongArch release**：`version=2.339.0, abi=both, publish=false`。
3. 失败基本只有一种：`patch does not apply`。到对应 ABI 的 runner 上：

   ```bash
   cd <work>   # build.sh --keep 会保留
   git apply --reject patches/000x-....patch
   # 修改 .rej 对应的源码，重新生成 patch
   git diff -- <files> > .github/loongarch/patches/000x-....patch
   ```

   同时检查 `abiX.env`：SDK 版本（取 LoongArch 最新 8.0.1xx）、node 版本（2.339+
   只有 `NODE24_VERSION`；ABI1.0 的可用 node 版本见 loongnix.cn 的
   <https://www.loongnix.cn/zh/api/nodejs/>）。

   补丁 0005 只追加 loongarch 分支、不绑定具体 node 版本；externals.sh 里的
   `NODE24_VERSION` 由 build.sh 用 sed 改成可被环境变量覆盖。
4. 冒烟通过后再次触发，`publish=true` 发布。

## 已知限制

- ABI1.0 / ABI2.0 产物不能混用（glibc 基线不同，SDK 也是两份不同二进制）。
- ABI1.0 的 node24 来自龙芯官方 mirror（当前 24.22.3），版本号可能低于上游
  pin 的版本（当前 24.24.0）；实际 action 的兼容性需按需验证。
- 当前 `build.sh` / 补丁集面向 actions/runner 2.339+（上游已移除 node20）。
  如需重建成 2.338.x，请用旧的补丁提交。
- 暂不做 `linux-musl-loongarch64`（alpine）；`abiX.env` 预留了 `FLAVOR`，将来
  增加 `alpine` 配置即可。
- 自托管 runner 跑在公共 fork 上：只允许 `workflow_dispatch` / `schedule`，
  不要开放 PR 触发。
- 产物里的 node 依赖 `libatomic.so.1`，目标机需要安装 `libatomic`（Loongnix 默认
  自带；极简容器里要显式安装）。

## 排错

| 现象 | 原因 |
|---|---|
| `Couldn't find a valid ICU package` | 镜像缺 `libicu` |
| `which: command not found` | 镜像缺 `which`（dev.sh 依赖） |
| `dotnet-install.sh` 404 | `_dotnetsdk/<ver>` 缺 `.<ver>` marker，build.sh 会补 |
| `patch does not apply` | 上游改了同一处，需要刷新 patch |
| node 下载失败 | 容器无代理；设置 `http(s)_proxy`，或把 tarball 预置进 `<cache>/downloads` |
| `Runner.Listener --version` 失败 | 产物与当前 ABI 不匹配，或运行时缺依赖 |
| `BuildConstants.cs` 报 `CS1010: Newline in constant` | 镜像缺 `glibc-langpack-en`，MSBuild 把 locale 警告混进了 `git rev-parse HEAD` 的输出 |
| lns8 `dnf` 报 `sigaction(SIGINT,,) error` | 某些 repo 元数据不可达，安装时加 `--setopt=skip_if_unavailable=1` |
| `tar` 报 `Assertion ... nss-systemd ... Aborted` | 容器有 nss-systemd 但没有 systemd；build.sh 已通过 `TAR_OPTIONS=--numeric-owner` 规避 |
| lns8 里 `git clone/fetch` 报 `sigprocmask ... Invalid argument` 或 `BUG: run-command.c:518` | git 2.27 + glibc 2.28 在 LoongArch 上的问题；workflow 的 build job 改用 codeload tarball，本地用 `build.sh --source <上游解压目录>` |
