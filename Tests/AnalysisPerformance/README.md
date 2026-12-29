# 网络分析应用性能验收

[预算及口径](../../docs/requirements/network-analysis.md#性能验收标准) · [集成前调试基线](../../docs/research/network-analysis-performance.md#第一阶段集成前基线)

在项目根目录运行，需要 macOS、Swift、Go、Python 3.11+。输出目录使用本机绝对路径。先确认供电状态，避免编译、备份和其他密集任务干扰计时。运行中保持机器唤醒。脚本不修改系统睡眠设置、代理、路由、DNS 或开机项。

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

## 发布前完整回归和稳定性

~~~bash
tools=Tests/AnalysisPerformance
python3 "$tools/run.py" "$work/new" --before "$work/old" --modes before,off,basic,details > "$work/rounds.jsonl"
python3 "$tools/summary.py" "$work/rounds.jsonl" > "$work/summary.csv"
python3 "$tools/run.py" "$work/new" --pages "$work/pages" --modes details --dashboard > "$work/pages.jsonl"
python3 "$tools/run.py" "$work/new" --pages "$work/basic" --modes basic --dashboard > "$work/basic.jsonl"
python3 "$tools/run.py" "$work/new" --soak "$work/new/seed" > "$work/soak.jsonl"
~~~

- 每组独立进程，按轮交替顺序。负载、回显和采样在外部进程，合计应用及直属内核。每个样本依次记录实际秒数、应用六项和内核六项。六项为 CPU 纳秒、RSS 字节、物理占用字节、写入字节、中断唤醒和能耗纳焦。系统不提供能耗时保留原始零值，不换算成电池续航。
- 3、10、100 表示每秒短连接数，每条回显 4 KiB。long 为 500 条连接各每秒回显 4 KiB，fast 为两条连接各每秒回显 500 块 64 KiB。speed 为两条连接连续回显 64 KiB，不限速。统计单向吞吐量。短连接计建连至读完，长连接单计每次收发。100 条短连接组单独保留 5 秒突发与后续提交期。每轮按累计上下行字节、连接数和缺口核对。--quick 仅用于冒烟检查，禁止混入正式样本。
- 出现错误时保留原始文件，排查后用 --cases 指定完整场景重跑。汇总表按模式取各轮中位数，峰值取最大值。复测另存，不覆盖失败轮。通过 `summary.py --readings` 导出每轮读数，传入的文件名会出现在 CSV 中，使用通用名称。
- 页面组使用 10 万主机名重复 30 次的 300 万条输入，按页记录展示前、打开、稳定展示、关窗和关窗 60 秒后。--dashboard 先打开普通概览再关闭，分别比较从未开窗和普通概览关窗后的基线。检查窗口实际可见性，加载失败或被遮挡时重测。可用 `--tabs websites services exits` 指定需要重测的页面。
- 长稳组使用单次进程、同一记录窗口，预置距当前整点 720、708、168、156 小时的样本。预热后每五分钟轮换日常、突发与空闲并核对账目，持续 24 小时。比对首尾各 30 分钟及保留期边界。任何中断都要单独记录，不能拼接短轮次。
