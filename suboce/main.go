// Suboce inbound MTR client. Use only for public IPv4 addresses you manage.
// No persistent state. Each measurement uses a fresh, server-issued permit.
package main

import (
	"bytes"
	"crypto/rand"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"github.com/gorilla/websocket"
	"io"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"runtime"
	"sort"
	"strings"
	"time"
)

const base = "https://www.suboce.com"
const agent = "Suboce-MTR-CLI/1.0"

var hc = &http.Client{Timeout: 25 * time.Second, CheckRedirect: func(*http.Request, []*http.Request) error { return http.ErrUseLastResponse }}

type Node struct {
	ID     string
	Name   string `json:"node_name"`
	City   string
	Line   int  `json:"line_type"`
	Public bool `json:"is_public"`
	Status string
}
type Stats struct {
	Avg  float64 `json:"avg_rtt_ms"`
	Sent int     `json:"packets_sent"`
	Recv int     `json:"packets_recv"`
}
type Hop struct {
	Number  int
	IP, ASN string
	Stats   *Stats `json:",omitempty"`
}
type Data struct {
	Type, Target, IP, ASN string
	Hop                   int
	Hops                  []Hop
	Info                  struct{ ASN string } `json:"ip_info"`
	Stats                 *Stats
}
type Result struct {
	Wanted, Actual string
	Substitute     bool
	Status         string
	Line           string
	Hops           []Hop
}

var labels = map[int]string{1: "电信", 3: "联通", 2: "移动"}
var cities = []string{"北京", "上海", "广州"}
var nearby = map[string][]string{"北京": {"天津", "河北唐山", "河北石家庄", "山西长治"}, "上海": {"江苏苏州", "江苏南通", "浙江宁波", "浙江杭州", "江苏盐城"}, "广州": {"广东佛山", "广东东莞", "广东中山", "广东深圳", "广东惠州"}}

func public(s string) bool {
	a, e := netip.ParseAddr(s)
	if e != nil || !a.Is4() || !a.IsGlobalUnicast() || a.IsPrivate() {
		return false
	}
	for _, p := range []string{"0.0.0.0/8", "100.64.0.0/10", "192.0.0.0/24", "192.0.2.0/24", "198.18.0.0/15", "198.51.100.0/24", "203.0.113.0/24", "240.0.0.0/4"} {
		if netip.MustParsePrefix(p).Contains(a) {
			return false
		}
	}
	return true
}
func self() string {
	for _, addr := range []string{"https://api.ipify.org", "https://ipv4.icanhazip.com"} {
		r, e := hc.Get(addr)
		if e != nil {
			continue
		}
		b, _ := io.ReadAll(io.LimitReader(r.Body, 64))
		r.Body.Close()
		if ip := strings.TrimSpace(string(b)); r.StatusCode == 200 && public(ip) {
			return ip
		}
	}
	return ""
}
func request(path string, obj, out any) error {
	method := "GET"
	var body io.Reader
	if obj != nil {
		method = "POST"
		b, e := json.Marshal(obj)
		if e != nil {
			return e
		}
		body = bytes.NewReader(b)
	}
	req, _ := http.NewRequest(method, base+path, body)
	req.Header.Set("Origin", base)
	req.Header.Set("User-Agent", agent)
	req.Header.Set("Content-Type", "application/json")
	r, e := hc.Do(req)
	if e != nil {
		return e
	}
	defer r.Body.Close()
	if r.StatusCode != 200 {
		return fmt.Errorf("HTTP %d，停止测试", r.StatusCode)
	}
	var v struct {
		Code int
		Data json.RawMessage
	}
	if e = json.NewDecoder(io.LimitReader(r.Body, 4<<20)).Decode(&v); e != nil {
		return e
	}
	if v.Code != 200 {
		return fmt.Errorf("站点未授权或服务异常 (code %d)", v.Code)
	}
	return json.Unmarshal(v.Data, out)
}
func match(list []Node, c string, line int, strict bool) (Node, bool) {
	choices := []string{c}
	if !strict {
		choices = append(choices, nearby[c]...)
	}
	for i, city := range choices {
		var found Node
		for _, n := range list {
			if !n.Public || n.Status != "online" || n.Line != line || n.ID == "" || !strings.Contains(n.Name, city) {
				continue
			}
			if found.ID == "" || len(n.Name) < len(found.Name) {
				found = n
			}
		}
		if found.ID != "" {
			return found, i > 0
		}
	}
	return Node{}, false
}
func clean(s string) string {
	return strings.Map(func(c rune) rune {
		if c < ' ' || c >= 127 && c <= 159 {
			return -1
		}
		return c
	}, s)
}
func merge(hops map[int]Hop, d Data) {
	switch d.Type {
	case "result_traceroute_result":
		for k := range hops {
			delete(hops, k)
		}
		for _, h := range d.Hops {
			if h.Number > 0 && h.Number <= 30 {
				hops[h.Number] = h
			}
		}
	case "mtr_hop_result", "ipv4_trace_hop":
		if d.Hop < 1 || d.Hop > 30 {
			return
		}
		h := hops[d.Hop]
		h.Number = d.Hop
		if d.IP != "" && d.IP != "*" && d.IP != h.IP {
			h = Hop{Number: d.Hop, IP: d.IP}
		}
		if d.Info.ASN != "" {
			h.ASN = d.Info.ASN
		} else if d.ASN != "" {
			h.ASN = d.ASN
		}
		if d.Stats != nil {
			h.Stats = d.Stats
		}
		hops[d.Hop] = h
	}
}

var errTransport = errors.New("网络传输失败")

func transport(stage string, e error) error {
	var ne net.Error
	if errors.As(e, &ne) && ne.Timeout() {
		return fmt.Errorf("%w：%s超时", errTransport, stage)
	}
	return fmt.Errorf("%w：%s中断 (%T)", errTransport, stage, e)
}
func probe(ip string, n Node) ([]Hop, error) {
	var id [16]byte
	if _, e := rand.Read(id[:]); e != nil {
		return nil, e
	}
	id[6] = id[6]&15 | 64
	id[8] = id[8]&63 | 128
	token := fmt.Sprintf("%x-%x-%x-%x-%x", id[:4], id[4:6], id[6:8], id[8:10], id[10:])
	meta := map[string]any{"sessionToken": token, "platform": runtime.GOOS + " " + runtime.GOARCH, "clientTimezone": time.Now().Location().String(), "processorCores": runtime.NumCPU(), "preferredLanguage": "zh-CN", "actionSource": "manual", "sourceTaskId": ""}
	task := map[string]any{"target": ip, "max_hops": 30, "count": 2, "protocol": "icmp", "port": 80, "dns": "", "node_ids": []string{n.ID}}
	var permit struct{ WSPath string }
	if e := request("/api/probe-permit", map[string]any{"action": "traceroute_mtr", "data": task, "clientMetadata": meta, "requestSignature": ""}, &permit); e != nil {
		return nil, e
	}
	u, e := url.Parse(permit.WSPath)
	if e != nil || u.IsAbs() || u.Host != "" || !strings.HasPrefix(u.Path, "/ws/frontend/") {
		return nil, errors.New("未获有效任务许可，可能需要人工验证")
	}
	dial := websocket.Dialer{Proxy: http.ProxyFromEnvironment, HandshakeTimeout: 22 * time.Second}
	conn, r, e := dial.Dial("wss://www.suboce.com"+permit.WSPath, http.Header{"Origin": {base}, "User-Agent": {agent}})
	if e != nil {
		if r != nil {
			return nil, fmt.Errorf("WebSocket HTTP %d", r.StatusCode)
		}
		return nil, transport("WebSocket 连接", e)
	}
	defer conn.Close()
	conn.SetReadLimit(2 << 20)
	conn.SetReadDeadline(time.Now().Add(55 * time.Second))
	hops := map[int]Hop{}
	for count := 0; count < 300; count++ {
		var m struct {
			Type string
			Node string `json:"node_id"`
			Data json.RawMessage
		}
		if e := conn.ReadJSON(&m); e != nil {
			return nil, transport("接收", e)
		}
		if m.Node != "" && m.Node != n.ID {
			return nil, errors.New("探针编号不匹配")
		}
		switch m.Type {
		case "complete", "all_complete":
			var a []Hop
			for _, h := range hops {
				a = append(a, h)
			}
			sort.Slice(a, func(i, j int) bool { return a[i].Number < a[j].Number })
			return a, nil
		case "error":
			return nil, errors.New("网站拒绝任务或节点异常，已停止")
		case "result":
			var kind struct{ Type string }
			if err := json.Unmarshal(m.Data, &kind); err != nil {
				return nil, err
			}
			if kind.Type != "mtr_hop_result" && kind.Type != "ipv4_trace_hop" && kind.Type != "result_traceroute_result" {
				continue
			}
			var d Data
			if err := json.Unmarshal(m.Data, &d); err != nil {
				return nil, err
			}
			if d.Target != "" && d.Target != ip {
				return nil, errors.New("目标不符")
			}
			merge(hops, d)
		default:
			if strings.Contains(m.Type, "captcha") || strings.Contains(m.Type, "verify") {
				return nil, errors.New("网站要求验证，已停止")
			}
		}
	}
	return nil, errors.New("任务未结束")
}
func classify(a []Hop) string {
	seen := map[string]bool{}
	var cn, old int
	var ambiguous bool
	for _, h := range a {
		s := strings.TrimPrefix(strings.ToUpper(h.ASN), "AS")
		seen[s] = true
		if strings.HasPrefix(h.IP, "59.43.") || s == "4809" {
			cn++
		}
		if strings.HasPrefix(h.IP, "202.97.") {
			old++
		}
		if h.IP == "223.120.161.6" || h.IP == "223.120.197.6" {
			ambiguous = true
		}
	}
	var tags []string
	switch {
	case cn >= 2 && old >= 1:
		tags = append(tags, "163 + CN2 混合（GT 待核）")
	case cn >= 3:
		tags = append(tags, "CN2（疑似 GIA）")
	case cn > 0:
		tags = append(tags, "CN2（等级待核）")
	case old > 0:
		tags = append(tags, "电信 163")
	case seen["4134"]:
		tags = append(tags, "AS4134（出口待核）")
	}
	if seen["9929"] {
		tags = append(tags, "联通 9929")
	} else if seen["4837"] {
		tags = append(tags, "联通 4837")
	}
	if seen["10099"] {
		tags = append(tags, "联通国际 10099")
	}
	switch {
	case seen["58807"]:
		tags = append(tags, "移动 CMIN2")
	case ambiguous:
		tags = append(tags, "移动 CMI / CMIN2 待核")
	case seen["58453"]:
		tags = append(tags, "移动 CMI")
	}
	if len(tags) == 0 {
		return "骨干未知"
	}
	return strings.Join(tags, " + ")
}
func outcome(a []Hop, ip string) (string, bool) {
	for _, h := range a {
		if h.IP == ip && h.Stats != nil && h.Stats.Recv > 0 && h.Stats.Sent >= h.Stats.Recv {
			s := h.Stats
			return fmt.Sprintf("%.1f ms  回应 %d/%d", s.Avg, s.Recv, s.Sent), true
		}
	}
	return "未确认终点回应", false
}
func run() int {
	strict := flag.Bool("strict", false, "仅北上广，缺少的节点跳过")
	one := flag.String("only", "", "按名称选择，用英文逗号分隔，如 北京电信,广州联通")
	dump := flag.Bool("json", false, "将包含逐跳记录的 JSON 输出至标准输出，进度发往标准错误")
	verbose := flag.Bool("v", false, "显示逐跳 IP 和 AS")
	flag.Usage = func() {
		fmt.Fprintln(os.Stderr, "用法：suboce [选项] [自己管理的公网 IPv4]，默认自动检测本机出口 IPv4")
		flag.PrintDefaults()
	}
	flag.Parse()
	if flag.NArg() > 1 {
		flag.Usage()
		return 1
	}
	ip := flag.Arg(0)
	if flag.NArg() == 0 {
		ip = self()
	}
	if !public(ip) {
		fmt.Fprintln(os.Stderr, "无法确定公网 IPv4，请手动指定")
		return 1
	}
	out := os.Stdout
	if *dump {
		out = os.Stderr
	}
	fmt.Fprintf(out, "速拨测 · 国内去程 → %s  |  每跳 2 次，线路仅按可见路径推测\n", ip)
	var list []Node
	if e := request("/api/ipv4nodes?position=ipv4_mtr", nil, &list); e != nil {
		fmt.Fprintln(os.Stderr, "节点查询失败：", e)
		return 1
	}
	var results []Result
	var good, exact, tried, failures int
	start := time.Now()
loop:
	for _, c := range cities {
		for _, line := range []int{1, 3, 2} {
			name := c + labels[line]
			if *one != "" && !strings.Contains(","+*one+",", ","+name+",") {
				continue
			}
			n, alt := match(list, c, line, *strict)
			r := Result{Wanted: name, Substitute: alt}
			if n.ID == "" {
				r.Status = "无可用节点"
				fmt.Fprintln(out, name, r.Status)
				results = append(results, r)
				continue
			}
			r.Actual = clean(n.Name)
			if !strings.Contains(r.Actual, labels[line]) {
				r.Actual += labels[line]
			}
			if tried > 0 {
				time.Sleep(12 * time.Second)
			}
			tried++
			fmt.Fprintf(out, "[%d] %s", tried, name)
			if alt {
				fmt.Fprintf(out, "（替补：%s）", r.Actual)
			} else if name != r.Actual {
				fmt.Fprintf(out, "（%s）", r.Actual)
			}
			fmt.Fprint(out, "  ")
			hops, e := probe(ip, n)
			if e != nil {
				r.Status = clean(e.Error())
				fmt.Fprintln(out, r.Status)
				results = append(results, r)
				failures++
				if errors.Is(e, errTransport) && failures < 2 {
					continue
				}
				break loop
			}
			failures = 0
			r.Hops = hops
			r.Line = classify(hops)
			status, ok := outcome(hops, ip)
			r.Status = status
			if ok {
				good++
				if !alt {
					exact++
				}
			}
			fmt.Fprintf(out, "%s  %s\n", r.Line, status)
			if *verbose {
				for _, h := range hops {
					fmt.Fprintf(out, "  %2d  %-16s %s\n", h.Number, clean(h.IP), clean(h.ASN))
				}
			}
			results = append(results, r)
		}
	}
	if len(results) == 0 {
		flag.Usage()
		return 1
	}
	total := 9
	if *one != "" {
		total = len(strings.Split(*one, ","))
	}
	fmt.Fprintf(out, "原城市到达 %d/%d，替补到达 %d，合计 %d/%d。\n", exact, total, good-exact, good, total)
	if *dump {
		if e := json.NewEncoder(os.Stdout).Encode(map[string]any{"target": ip, "started": start, "results": results}); e != nil {
			return 1
		}
	}
	if good != total {
		return 2
	}
	return 0
}
func main() { os.Exit(run()) }
