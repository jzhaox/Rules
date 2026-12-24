# 速拨测三网去程

在自己管理的 Linux VPS 上运行。程序获取本机出口 IPv4，向速拨测提交 ICMP 路由测试。测量方向是国内探针到该 IP。支持 x86_64 和 ARM64，无需 root、Python、Node 或浏览器。

```sh
curl -fsSL https://raw.githubusercontent.com/jzhaox/Rules/main/suboce.sh | sh
```

启动脚本下载对应的 gzip 压缩包，解压并校验 SHA-256，然后运行。正常退出后清理临时文件。需要 curl、gzip、sha256sum、mktemp 和有效的 CA 证书。若 /tmp 禁止执行，请为 sh 指定允许执行的 TMPDIR。不会修改系统包或防火墙。

### 可选参数

把下列任意一行的 sh 命令放到上面管道右侧。选项放在 IP 前面。

```sh
sh -s -- -strict
sh -s -- -only 广州电信,上海联通 -v
sh -s -- -json > route.json
sh -s -- -v "$MY_VPS_IPV4"
```

- 默认按北京、上海、广州的电信、联通和移动顺序串行检测。每组使用一个在线探针，间隔至少 12 秒。缺少本城市节点时选择附近同运营商探针，明确标为替补。城市按网站标签展示，不核实探针物理位置。严格模式跳过缺失节点。
- 默认用 api.ipify.org 查询出口 IPv4，失败时用 ipv4.icanhazip.com。若 VPS 有多个 IP、NAT 或代理，请指定实际要测的公网 IPv4。目标 IP、所选节点、平台和随机会话标识等会提交给速拨测。仅用于自己管理的地址。
- 每跳请求 2 次，仅作路径抽样。终点显示平均往返时间和回应数。中间跳超时或终点禁 Ping 时，不能用它判断真实业务丢包。线路根据可见 IP 和 AS 推测，不能确认付费产品。AS 标注有冲突时保留不确定标记。
- 使用网站当前页面的任务许可流程及 WebSocket。没有服务可用性保证。遇到网站拒绝、验证或限流时停止，不自动重试。单次传输中断会跳到下一组。退出码 0 代表所选组均到达（可含替补），2 代表未全部到达，1 代表启动或参数错误。
- 工具与速拨测无隶属关系。请遵守站点限制，不要高频或并行批量运行。

### 从源码构建

在本目录使用 Go 1.27.5 执行。第三方依赖许可见 NOTICE。

```sh
go test ./...
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 go build -trimpath -buildvcs=false -ldflags='-s -w' -o suboce .
```
