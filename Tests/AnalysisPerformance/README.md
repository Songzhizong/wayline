# 网络分析应用性能验收

[预算及口径](../../docs/requirements/network-analysis.md#性能验收标准) · [集成前调试基线](../../docs/research/network-analysis-performance.md#第一阶段集成前基线)

在项目根目录运行，需要 macOS、Swift、Go、Python 3.11+。输出目录使用本机绝对路径。先确认供电状态，避免编译、备份和其他密集任务干扰计时。运行中保持机器唤醒。脚本不修改系统睡眠设置、代理、路由、DNS 或开机项。

## 本地正式版日常观测

[独立采样器](../../Scripts/monitor-stability.py)用于维护者自行试用，不参与打包，也不运行负载回放。可自然休眠。需要 macOS、Command Line Tools 和 Python 3.11+，使用普通用户在项目根目录操作。

1. 安装并打开 `/Applications/Wayline.app` 中的正式版。需要试用网络分析时，从介绍页启用。网站明细可以保持关闭。若要复盘应用事件，可在「设置 → 高级 → 日志与诊断」启用「保存日志到磁盘」，无需保存 Mihomo 内核日志。
2. 执行 `./Scripts/monitor-stability.py start`。默认后台运行 24 小时，可指定 `--hours 8` 等时长。终端可关闭，不安装开机任务。重启或注销后若需继续，重新启动采样，旧数据保留。
3. 执行 `./Scripts/monitor-stability.py status` 核对最近一轮。正常可见 `app`，代理启动后还可能出现 `core` 或 `managed`。若首轮还没启动代理，等一分钟再查。可用 `./Scripts/monitor-stability.py stop` 提前停止，不影响应用。
4. 用 `./Scripts/monitor-stability.py report` 查看最近一轮摘要和 CSV 路径。每轮独立保存在 `~/Library/Application Support/WaylineStability/`，目录 0700，文件 0600，不上传。分析完可自行删除已结束的会话目录。记录出现卡顿的大致时间即可，避免分享原始日志。

每 60 秒按正式版路径和父子关系查找进程，记录时间、PID、启动标识、CPU 时间、RSS、物理占用、系统计入的写入量、中断唤醒和能耗计数。主窗口依据应用在屏幕上的正常层窗口尺寸估计，隐藏、最小化和切换空间也可能导致不可见。仅统计历史库及 WAL、SHM 的文件大小，不读库内容、不读取命令行、窗口标题或网络请求。采样器自身行标为 `sampler`。未能读取的进程计数器留空，窗口状态和文件大小未知记为 -1。

`core` 是应用直接启动的内核，`managed` 是正式版系统服务托管的内核。可能含临时测速或独立 DNS 进程，未发现内核也可能是权限限制，不能据此断言代理中断。进程实例数不等于崩溃次数。单核 CPU 100% 表示占满一个逻辑核。摘要在同组进程集合不变且读数完整的连续区间计算增量，跳过长间隔、明显休眠和时钟跳变。分钟级观测可能漏掉瞬时峰值和短命进程，无法单独证明内存泄漏或功能增量开销。

系统服务托管的内核可能拒绝普通用户读取完整资源计数。此时采样器以当前用户调用 `/bin/ps`，核对 PID、父进程和进程名后，只取累计 CPU 时间（精度 0.01 秒）与 RSS。状态显示 `managed(仅 CPU 和 RSS)` 表示这两项采集正常。物理占用、写入量、中断唤醒和能耗字段留空，报告只累计有计数器的区间，不能把主应用的写入量当作应用和内核的合计。若显示「不可读」，该轮未获得有效读数。无需 sudo。

运行 `python3 -I Tests/AnalysisPerformance/test_stability.py` 可隔离验证启停、防重复启动、进程重启、两类内核归属、托管内核权限受限时的读数和汇总、历史库大小和权限。测试使用临时空闲进程，不操作正式版。

### 采样器开销短测

x86_64 本机使用空闲应用、直属内核及模拟系统服务托管的内核，均为临时同用户进程。用 `/usr/bin/time -l` 测采样进程峰值，按首末采样器累计 CPU 时间差除以间隔数，排除一次性启动和编译。未接管真实网络，未验证特权进程可读性。

| 采样方式 | 样本数 | 每次 CPU 时间 | 峰值 RSS | 峰值物理占用 |
| --- | ---: | ---: | ---: | ---: |
| 间隔 60 秒，120 秒 | 3 | 1.49 ms | 9.41 MiB | 3.14 MiB |
| 间隔 10 毫秒，26 秒 | 1,970 | 1.35 ms | 10.02 MiB | 3.74 MiB |

按 60 秒间隔折算，持续采样约占单核 0.0025%。按四行一组的 CSV 样本外推，全天约 0.47 MiB，实际大小取决于进程数与计数器位数。文件长度不代表物理磁盘写入量。本次短测中两个内核均可直接读取完整计数，不含权限受限时启动 `ps` 的成本。短测仅评估采样器本身，不代表正式版全天表现。

## 优化构建

使用正式应用的优化选项、签名内核、AppSession 和 LocalProxy 后台循环。隔离测试入口替代安装入口，用内存配置启动 DIRECT，本机随机端口只监听回环。每轮使用临时统计库。不安装应用或特权服务，不读取用户配置，不覆盖已发布产物。对照源码来自接入分析前的 7446abf，包含该版本内核补丁。先单独构建两份应用和磁盘回放。

~~~bash
work="$(mktemp -d)"
./Scripts/build-analysis-performance.sh "$work/old" baseline
./Scripts/build-analysis-performance.sh "$work/new" candidate
python3 Scripts/test-traffic-replay.py --release > "$work/disk.csv"
"$work/new/seed" "$work/pages"
"$work/new/seed" "$work/basic" basic
~~~

## 开发阶段缩短验证

复用同版本已完成的空闲、100 条短连接、吞吐和磁盘结果。下列命令不启动长稳。每秒 10 条、500 条长连接与限速高速传输分别预热 10 秒、采样 60 秒，做一轮。汇总保留 partial 标记，表示未达到发布所需轮数。页面组预热 10 秒，普通概览关窗等待 60 秒，再逐页记录打开前 5 秒、加载 10 秒、展示 15 秒、关窗 60 秒及之后 5 秒。

~~~bash
tools=Tests/AnalysisPerformance
python3 "$tools/run.py" "$work/new" --development --before "$work/old" --modes before,off,basic,details > "$work/dev.jsonl"
python3 "$tools/run.py" "$work/new" --development --pages "$work/pages" --modes details --dashboard > "$work/details-pages.jsonl"
python3 "$tools/run.py" "$work/new" --development --pages "$work/basic" --modes basic --dashboard > "$work/basic-pages.jsonl"
~~~

### 关闭记录及关窗恢复专项复测

仅用于开发诊断。关闭记录组和集成前组以每秒 10 条短连接交错运行 3 对，每轮独立进程预热 5 秒、计量 20 秒，含预热共 250 条。汇总始终标为 partial。关窗组用同一进程连续两次打开分析总览，分别与普通概览关窗和上一轮关窗比较。每次关窗仍等待 60 秒。两组依次运行，避免构建或其他负载重叠。

~~~bash
tools=Tests/AnalysisPerformance
python3 "$tools/run.py" "$work/new" --development --pages "$work/pages" --modes details --dashboard --tabs overview overview > "$work/pages-repeat.jsonl"
python3 "$tools/run.py" "$work/new" --before "$work/old" --focused > "$work/off-short.jsonl"
python3 "$tools/summary.py" "$work/off-short.jsonl"
~~~

## 发布前性能回归

~~~bash
tools=Tests/AnalysisPerformance
python3 "$tools/run.py" "$work/new" --before "$work/old" --modes before,off,basic,details > "$work/rounds.jsonl"
python3 "$tools/summary.py" "$work/rounds.jsonl" > "$work/summary.csv"
python3 "$tools/run.py" "$work/new" --pages "$work/pages" --modes details --dashboard > "$work/pages.jsonl"
python3 "$tools/run.py" "$work/new" --pages "$work/basic" --modes basic --dashboard > "$work/basic.jsonl"
~~~

- 每组独立进程，按轮交替顺序。负载、回显和采样在外部进程，合计应用及直属内核。每个样本依次记录实际秒数、应用六项和内核六项。六项为 CPU 纳秒、RSS 字节、物理占用字节、写入字节、中断唤醒和能耗纳焦。系统不提供能耗时保留原始零值，不换算成电池续航。
- 3、10、100 表示每秒短连接数，每条回显 4 KiB。long 为 500 条连接各每秒回显 4 KiB，fast 为两条连接各每秒回显 500 块 64 KiB。speed 为两条连接连续回显 64 KiB，不限速。统计单向吞吐量。短连接计建连至读完，长连接单计每次收发。100 条短连接组单独保留 5 秒突发与后续提交期。每轮按累计上下行字节、连接数和缺口核对。--quick 仅用于冒烟检查，禁止混入正式样本。
- 出现错误时保留原始文件，排查后用 --cases 指定完整场景重跑。汇总表按模式取各轮中位数，峰值取最大值。复测另存，不覆盖失败轮。通过 `summary.py --readings` 导出每轮读数，传入的文件名会出现在 CSV 中，使用通用名称。
- 页面组使用 10 万主机名重复 30 次的 300 万条输入，按页记录展示前、打开、稳定展示、关窗和关窗 60 秒后。--dashboard 先打开普通概览再关闭，分别比较从未开窗和普通概览关窗后的基线。检查窗口实际可见性，加载失败或被遮挡时重测。可用 `--tabs websites services exits` 指定需要重测的页面。

[网络分析发布前验收](../../docs/requirements/network-analysis.md#性能验收标准)不要求运行 `--soak`。工具保留供后续专项排查使用。
