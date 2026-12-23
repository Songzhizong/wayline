# 阶段 C · 仅供人工复核

本实验包在用户可写的开发目录中，只能报告身份、版本和 Ping。不要将它用于正式系统操作。使用非同步的本地目录，同一台 Mac 只使用一个副本。同名旧实验如仍注册，先用原包清理。禁止覆盖、移动或删除注册中的包。不要以 sudo 运行脚本。

## 1. 仅构建及预检

从 Experiments/Helper/StageC 执行。先完成[阶段 B](../README.md)。以下命令不注册服务。

```sh
./build.sh
./build-auth.sh
./preflight.sh
```

先签 daemon 后签 App。预检核对所有权、权限、plist、双架构、签名、系统任务及 Mach 名称冲突。构建拒绝覆盖 Artifacts 中已有候选包。若有冲突、证书不匹配或出现未知状态，停止并核对原包。不要用另一个副本尝试注销。

```sh
manager=Artifacts/WaylineHelperLabC.app/Contents/MacOS/WaylineLabManager
label=local.wayline.helperlab.c.daemon
shasum -a 256 -c Work/package.sha256
"$manager" status
```

正常预检为 notRegistered。首次运行可能返回 notFound 和退出码 65。先检查系统日志、服务记录和包布局，无法确认仅缺少首次登记记录时停止。此处可结束无特权复核。

## 2. 可选的系统登记

仅在设备管理员同意改变后台项目状态、已读完清理步骤并愿意保留原包时执行。系统可能要求手动批准，也可能因公证要求拒绝。不得绕过系统检查。注册使用包内 plist，launchd 按需以 root 运行 daemon，无需手动向 /Library 复制任何文件。

根据上一步结果只执行一条。notRegistered 且预检完全通过时执行

```sh
"$manager" register --confirm "$label"
```

只有经人工核实首次 notFound 确属缺失记录、其他检查全部通过，且单独同意首次尝试时，才改用

```sh
"$manager" first-attempt --confirm-missing-record "$label"
```

即使命令失败也重新运行 `"$manager" status`。若为 requiresApproval，在系统设置的登录项与扩展中核实本实验项，再决定是否批准。不要循环注册。只有 enabled 时继续。以下操作会按需启动服务，探针核对版本、随机回显、PID 与 UID/EUID 0。身份测试还会发出预期被拒绝的无效请求。

```sh
"$manager" probe
./test-auth.sh
```

期望合法请求前后均成功，错误标识、临时签名及错误服务端要求均被拒。仅凭连接中断无法判定拒绝原因，必要时在本机对照系统日志。实验服务最多运行 60 秒，服务退出后注册仍然存在。

## 3. 注销和清理

仅对本轮登记、状态为 enabled 或 requiresApproval 的实验包执行。包括登记报错但已留下记录的情况。

```sh
"$manager" unregister --confirm "$label"
"$manager" status
launchctl print "system/$label"
launchctl print system | grep -F local.wayline.helperlab.c.probe
pgrep -x WaylineLabDaemon
```

确认 notRegistered、系统任务查询明确显示找不到该服务、Mach 名称和活动进程均无匹配。最后三条在无残留时预期返回非零，权限错误不算通过。注销超时、状态不明或仍有残留时保留原包和 Work，先排查。不要重置全局后台任务数据库。系统可能保留历史批准记录。

确认未登记或已完成清理后，才可删除本实验目录下的 Artifacts 和 Work。更新复测应先注销旧包，再改变客户端或 daemon 版本标记，重建整包，重新预检、登记和握手。逐次记录是否需重新批准。不要原地替换已签名包内的工具。
