package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"flag"
	"fmt"
	"io"
	"log"
	"net"
	"net/http"
	"os"
	"os/signal"
	"sort"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
)

const (
	maxTLSMessage = 128 * 1024
	maxHTTPHeader = 64 * 1024

	maxUpstreamCandidates = 6

	// 上游 TLS 首包（ServerHello 记录）等待时间。
	// 实测本网络到 GitHub 边缘的 RTT 在 200~600ms 波动，慢的时候首包要 600ms 以上，
	// 原来 1.5 秒对慢链路偏紧：还没等回包就被判死、拉黑，下次又轮到这个地址。
	// 放宽到 2.5 秒，给慢链路留余量；真正被阻断的地址会在下面 probeFlightTimeout
	// 内以「握手不完整」被识别，不再只靠首包时间一刀切。
	upstreamFirstByteTimeout = 2500 * time.Millisecond

	// 读完 ServerHello 之后，继续读服务端握手剩余部分（Certificate / Finished 等）
	// 的时间窗口。实测可用节点在 ServerHello 后 300~600ms 内会把后续 flight 发完，
	// 1.5 秒足够；超过这个窗口仍凑不够字节就判定「握手不完整」，拉黑该地址。
	probeFlightTimeout = 1500 * time.Millisecond

	// 读后续记录时单次等待的静默间隔。服务端 flight 是一串记录连续到达的，
	// 中间停顿超过这个值说明要么已经发完（会话恢复等小 flight），要么被掐断。
	probeQuietGap = 350 * time.Millisecond

	// 服务端完整握手 flight 至少应有这么多字节（含 ServerHello）。
	// 实测 github.com 各边缘节点完整 flight 约 3KB 起（证书链），
	// 只回了 ServerHello（~100 字节）或只多回一个加密记录就被掐断的节点必须判失败 ——
	// 这正是「中继日志显示已转发、浏览器却一直转圈」的根因。
	probeMinFlightBytes = 2048
	// 静默间隔到达时，非会话恢复的 TLS 1.3 链路至少已收到这么多字节才接受
	// （覆盖证书链偏小的域名；被掐在第一个加密记录 ~570 字节的仍会被拒绝）。
	probeMinQuietBytes = 1024
	// 会话恢复（ServerHello 带 pre_shared_key）时服务端 flight 本来就只有
	// ServerHello + 少量加密记录，静默后达到这个字节数即接受。
	probeMinResumeBytes = 150

	// 严格绑定模式的单次请求总预算。
	// 错峰并发竞速（见 dialPinned），总预算覆盖首包 2.5s + flight 1.5s 的最坏单次探测
	// 再多一轮余量；超过就放弃并返回错误，避免把客户端拖死。
	pinnedDialBudget     = 15 * time.Second
	pinnedAttemptTimeout = 4500 * time.Millisecond
	// 非优选模式候选地址的错峰间隔：按绑定顺序依次延后启动，
	// 前一个地址先跑，只有它还没成功才轮到下一个。
	pinnedStaggerDelay = 600 * time.Millisecond

	// 被判定失败的地址拉黑时长。校园网对 GitHub 边缘是分钟级轮换封锁，
	// 3 分钟太长：地址恢复后还要被晾很久，期间只能落到更差的候选。
	// 缩短到 45 秒，既避开当前这轮封锁，又能在下一轮及时用回好地址。
	badIPDuration  = 45 * time.Second
	goodIPDuration = 10 * time.Minute

	// 心跳间隔：进程正常时每 15 秒刷新一次 alive 文件。
	// 进程卡死（goroutine 停摆、被系统冻结）时文件停止更新，
	// 守护进程据此在 45 秒内发现并重启 —— 只看进程在不在是查不出这种状态的。
	aliveInterval = 15 * time.Second

	// TLS record header：ContentType(1) + Version(2) + Length(2)
	tlsRecordHeaderLen      = 5
	tlsContentTypeHandshake = 0x16
	tlsContentTypeAlert     = 0x15

	// 上游至少要回传这么多字节才认为这条链路真的可用。
	// 仅仅 TCP 握手成功 + 有首字节是不够的，详见 probeUpstream 注释。
	minHealthyUpstreamBytes = 512

	// 首个 DNS 源返回结果后，等待其余源补充候选 IP 的宽限窗口。
	// 实测 600ms 过短：会漏掉更优 IP，导致中继选到无响应的地址
	// （20.205.243.168 超时，而同域名下 140.82.114.6 正常）。
	// 1.5s 能在候选完整性与首屏延迟之间取得平衡。
	resolveGraceWindow = 1500 * time.Millisecond
)

type resolveFunc func(context.Context, string) ([]net.IP, error)
type invalidateFunc func(string)

type Relay struct {
	resolve      resolveFunc
	invalidate   invalidateFunc
	verbose      bool
	allowPrivate bool
	allowed      *DomainAllowlist
	seeds        *SeedIPs
	denied       *DeniedIPs
	// pinned 非 nil 时进入非优选模式：不做解析、不做探测，
	// 域名只连绑定的那个 IP。
	pinned *PinnedIPs
}

// DomainAllowlist restricts which hostnames the relay will forward.
// Entries are either an exact name ("github.com") or a wildcard suffix
// ("*.githubusercontent.com", which also matches the bare apex).
// A nil or empty allowlist permits every domain, preserving the previous
// open-proxy behaviour.
type DomainAllowlist struct {
	exact     map[string]bool
	suffixes  []string
	allowAll  bool
	populated int
}

func NewDomainAllowlist(entries []string) *DomainAllowlist {
	list := &DomainAllowlist{exact: map[string]bool{}}
	for _, raw := range entries {
		entry := strings.ToLower(strings.TrimSpace(raw))
		if entry == "" || strings.HasPrefix(entry, "#") {
			continue
		}
		entry = strings.TrimSuffix(entry, ".")
		switch {
		case entry == "*":
			list.allowAll = true
		case strings.HasPrefix(entry, "*."):
			suffix := entry[1:] // keep the leading dot: ".githubusercontent.com"
			if len(suffix) > 1 {
				list.suffixes = append(list.suffixes, suffix)
				list.populated++
			}
		default:
			list.exact[entry] = true
			list.populated++
		}
	}
	return list
}

// loadAllowlistFile reads one entry per line, ignoring blanks and # comments.
func loadAllowlistFile(path string) (*DomainAllowlist, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	lines := strings.Split(string(data), "\n")
	entries := make([]string, 0, len(lines))
	for _, line := range lines {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		// Strip inline comments such as "github.com  # main site".
		if index := strings.IndexByte(line, '#'); index >= 0 {
			line = strings.TrimSpace(line[:index])
		}
		if line != "" {
			entries = append(entries, line)
		}
	}
	return NewDomainAllowlist(entries), nil
}

func (d *DomainAllowlist) Empty() bool {
	return d == nil || d.allowAll || d.populated == 0
}

func (d *DomainAllowlist) Allows(domain string) bool {
	if d == nil || d.allowAll || d.populated == 0 {
		return true
	}
	domain = strings.ToLower(strings.TrimSuffix(domain, "."))
	if d.exact[domain] {
		return true
	}
	for _, suffix := range d.suffixes {
		if strings.HasSuffix(domain, suffix) {
			return true
		}
		// "*.example.com" should also accept the bare apex "example.com".
		if domain == strings.TrimPrefix(suffix, ".") {
			return true
		}
	}
	return false
}

// DeniedIPs blocks specific upstream addresses, either globally or for one
// domain only.
//
// 背景（实测）：Fastly 边缘节点 185.199.108.133 用一张 CN=*.github.io 的
// 通配证书应答任何 SNI，且 SAN 里包含 github.com —— 也就是说：
//  1. probeUpstream 读到的第一个 TLS record 是 0x16 Handshake，放行；
//  2. 即使加证书主机名校验，VerifyHostname("github.com") 也会通过。
//
// 真正的拒绝发生在 HTTP 应用层（"500 Domain Not Found" / Fastly error page）。
// TLS 层无从分辨，所以只能靠静态黑名单排除。
//
// 必须支持「按域名」而不是一刀切：185.199.108.133 对 avatars / raw /
// user-images 是正常工作的（实测成功传回数据），全局封禁会打掉图片资源。
//
// 文件格式（每行一条，# 开头为注释）：
//
//	185.199.108.133                  # 所有域名都拒绝
//	github.com 185.199.108.133       # 只对 github.com 拒绝
type DeniedIPs struct {
	global map[string]bool
	// byDomain 的值同样用字符串形式的 IP 作键，便于 O(1) 判断。
	byDomain map[string]map[string]bool
}

func NewDeniedIPs() *DeniedIPs {
	return &DeniedIPs{
		global:   map[string]bool{},
		byDomain: map[string]map[string]bool{},
	}
}

// Add records one deny rule. A rule with an empty domain applies to every
// hostname; otherwise it only applies to that exact domain.
func (d *DeniedIPs) Add(domain, ip string) {
	if d == nil {
		return
	}
	domain = strings.ToLower(strings.TrimSuffix(strings.TrimSpace(domain), "."))
	parsed := net.ParseIP(strings.TrimSpace(ip))
	if parsed == nil {
		return
	}
	if v4 := parsed.To4(); v4 != nil {
		parsed = v4
	}
	key := parsed.String()
	if domain == "" || domain == "*" {
		d.global[key] = true
		return
	}
	if d.byDomain[domain] == nil {
		d.byDomain[domain] = map[string]bool{}
	}
	d.byDomain[domain][key] = true
}

// Denies reports whether this address must never be used for the domain.
func (d *DeniedIPs) Denies(domain, ip string) bool {
	if d == nil {
		return false
	}
	parsed := net.ParseIP(ip)
	if parsed == nil {
		return false
	}
	if v4 := parsed.To4(); v4 != nil {
		parsed = v4
	}
	key := parsed.String()
	if d.global[key] {
		return true
	}
	if perDomain, ok := d.byDomain[strings.ToLower(strings.TrimSuffix(domain, "."))]; ok {
		return perDomain[key]
	}
	return false
}

// Len reports how many rules were loaded (global + per-domain).
func (d *DeniedIPs) Len() int {
	if d == nil {
		return 0
	}
	total := len(d.global)
	for _, perDomain := range d.byDomain {
		total += len(perDomain)
	}
	return total
}

// loadDenyFile reads deny rules. A missing file is not fatal: the deny list is
// an optional safety net, and refusing to start would take GitHub access down.
func loadDenyFile(path string) (*DeniedIPs, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	denied := NewDeniedIPs()
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if index := strings.IndexByte(line, '#'); index >= 0 {
			line = strings.TrimSpace(line[:index])
		}
		fields := strings.Fields(line)
		switch len(fields) {
		case 1:
			denied.Add("", fields[0])
		case 2:
			denied.Add(fields[0], fields[1])
		}
	}
	return denied, nil
}

// PinnedIPs holds strictly bound "domain -> IP" mappings for non-optimal mode.
//
// 非优选模式下中继不做 DoH/UDP 解析、不做并发探测选优，
// 直接按各上游 hosts 源里「域名 -> IP」的绑定关系转发。
// 与 SeedIPs 的区别：
//   - SeedIPs 是兜底候选，会被并入解析结果一起竞速；
//   - PinnedIPs 是唯一来源，域名只会连它绑定的那一个 IP。
type PinnedIPs struct {
	byDomain map[string][]net.IP
}

func NewPinnedIPs() *PinnedIPs {
	return &PinnedIPs{byDomain: map[string][]net.IP{}}
}

// Add records one "domain IP" pair, ignoring malformed entries and duplicates.
func (p *PinnedIPs) Add(domain, ip string) {
	if p == nil {
		return
	}
	domain = strings.ToLower(strings.TrimSuffix(strings.TrimSpace(domain), "."))
	ip = strings.TrimSpace(ip)
	if domain == "" || ip == "" {
		return
	}
	parsed := net.ParseIP(ip)
	if parsed == nil {
		return
	}
	// 只收 IPv4：本中继的候选校验（validUpstreamIP）也只放行 IPv4，
	// 收下 IPv6 会让 Len() 虚高，掩盖「这个域名其实没有可用绑定」。
	v4 := parsed.To4()
	if v4 == nil {
		return
	}
	parsed = v4
	for _, existing := range p.byDomain[domain] {
		if existing.Equal(parsed) {
			return
		}
	}
	p.byDomain[domain] = append(p.byDomain[domain], parsed)
}

// Lookup returns the bound addresses for a domain (nil when unbound).
//
// 只做精确匹配：非优选模式的前提就是「IP 与域名严格绑定」，
// 任何形式的模糊匹配都会破坏这个前提。
func (p *PinnedIPs) Lookup(domain string) []net.IP {
	if p == nil {
		return nil
	}
	domain = strings.ToLower(strings.TrimSuffix(strings.TrimSpace(domain), "."))
	ips := p.byDomain[domain]
	if len(ips) == 0 {
		return nil
	}
	return append([]net.IP(nil), ips...)
}

// Len reports how many domains carry a pinned address.
func (p *PinnedIPs) Len() int {
	if p == nil {
		return 0
	}
	return len(p.byDomain)
}

// loadPinnedFile reads "domain IP [IP...]" lines, ignoring blanks and # comments.
// 一行可以带多个地址：优选结果写成「域名 最快IP 备用IP...」，一个域名一行，
// 中继按顺序尝试（最快的那条排在最前）。
func loadPinnedFile(path string) (*PinnedIPs, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	pinned := NewPinnedIPs()
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if index := strings.IndexByte(line, '#'); index >= 0 {
			line = strings.TrimSpace(line[:index])
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		for _, ip := range fields[1:] {
			pinned.Add(fields[0], ip)
		}
	}
	return pinned, nil
}

// loadVhostFile reads "local-address domain [domain...]" lines and returns
// the distinct loopback addresses the relay has to listen on.
//
// 127.0.0.1 is always included: it is the fallback address written into hosts
// for any domain missing from the map, and the shell side probes it to decide
// whether the relay is up at all.
func loadVhostFile(path string) ([]string, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	const maxAddresses = 128
	seen := map[string]bool{"127.0.0.1": true}
	out := []string{"127.0.0.1"}
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if index := strings.IndexByte(line, '#'); index >= 0 {
			line = strings.TrimSpace(line[:index])
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		ip := net.ParseIP(fields[0])
		if ip == nil || ip.To4() == nil || !ip.IsLoopback() {
			continue
		}
		key := ip.To4().String()
		if seen[key] {
			continue
		}
		if len(out) >= maxAddresses {
			break
		}
		seen[key] = true
		out = append(out, key)
	}
	return out, nil
}

// SeedIPs holds statically configured fallback addresses per domain.
//
// 中继模式下 hosts 里的真实 IP 全部被剔除（域名指向 127.0.0.1），真实 IP 靠
// DoH/UDP 解析。实测 DoH 与 UDP 会同时全部超时，此时解析直接失败、请求挂死。
// 这份静态池（来自 GitHub520 等经可用性验证的源）就是兜底：
// 解析失败时启用，解析成功时也并入候选，让选优有更多可选节点。
type SeedIPs struct {
	byDomain map[string][]net.IP
}

func NewSeedIPs() *SeedIPs {
	return &SeedIPs{byDomain: map[string][]net.IP{}}
}

// Add records one "domain IP" pair, ignoring malformed entries and duplicates.
func (s *SeedIPs) Add(domain, ip string) {
	if s == nil {
		return
	}
	domain = strings.ToLower(strings.TrimSuffix(strings.TrimSpace(domain), "."))
	ip = strings.TrimSpace(ip)
	if domain == "" || ip == "" {
		return
	}
	parsed := net.ParseIP(ip)
	if parsed == nil {
		return
	}
	// 只收 IPv4，与 PinnedIPs 一致：validUpstreamIP 不会放行 IPv6。
	v4 := parsed.To4()
	if v4 == nil {
		return
	}
	parsed = v4
	for _, existing := range s.byDomain[domain] {
		if existing.Equal(parsed) {
			return
		}
	}
	s.byDomain[domain] = append(s.byDomain[domain], parsed)
}

// Lookup returns the static candidates for a domain (nil when none).
func (s *SeedIPs) Lookup(domain string) []net.IP {
	if s == nil {
		return nil
	}
	domain = strings.ToLower(strings.TrimSuffix(strings.TrimSpace(domain), "."))
	ips := s.byDomain[domain]
	if len(ips) == 0 {
		return nil
	}
	return append([]net.IP(nil), ips...)
}

// Len reports how many domains carry static candidates.
func (s *SeedIPs) Len() int {
	if s == nil {
		return 0
	}
	return len(s.byDomain)
}

// loadSeedFile reads "domain IP" lines, ignoring blanks and # comments.
// A missing or unreadable file is not fatal: seeds are an optional fallback,
// so the relay must still start without them.
func loadSeedFile(path string) (*SeedIPs, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	seeds := NewSeedIPs()
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		if index := strings.IndexByte(line, '#'); index >= 0 {
			line = strings.TrimSpace(line[:index])
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		seeds.Add(fields[0], fields[1])
	}
	return seeds, nil
}

func main() {
	httpAddr := flag.String("http", "127.0.0.1:80", "HTTP listen address")
	httpsAddr := flag.String("https", "127.0.0.1:443", "HTTPS listen address")
	verbose := flag.Bool("verbose", false, "log individual connections")
	allowFile := flag.String("allowlist", "", "file with allowed domains, one per line; "+
		"supports exact names and *.suffix wildcards; empty or missing file allows all")
	seedFile := flag.String("seed", "", "file with static fallback addresses, one \"domain IP\" per line; "+
		"used when DoH/UDP resolution fails")
	denyFile := flag.String("deny", "", "file with addresses that must never be used as upstream, "+
		"one \"IP\" (all domains) or \"domain IP\" (one domain) per line")
	pinnedFile := flag.String("pinned", "", "non-optimal mode: file with strictly bound \"domain IP\" lines; "+
		"the relay skips DoH/UDP resolution and tries only these addresses")
	vhostFile := flag.String("vhost", "", "file with \"local-address domain [domain...]\" lines; the relay "+
		"additionally listens on every listed loopback address. Domains with different upstreams must not "+
		"share one local address: browsers reuse an existing HTTP/2 connection for another host that "+
		"resolves to the same IP when the certificate covers both, and the request then reaches the "+
		"wrong upstream (e.g. \"Fastly error: unknown domain\")")
	aliveFile := flag.String("alive", "", "heartbeat file, rewritten every 15s while the process is healthy; "+
		"the module's daemon restarts the relay when the file stops being updated (a wedged process still "+
		"holds its listening sockets, so checking that the PID exists is not enough)")

	// hosts 优选模式（实验性）：一次性离线测速，产出新的绑定表后退出。
	// 不监听端口、不转发流量，与中继运行模式互斥。
	optimizeIn := flag.String("optimize", "", "run the speed-test optimiser on this candidate file and exit; "+
		"expects \"domain IP\" lines, possibly several addresses per domain")
	optimizeOut := flag.String("optimize-out", "", "where the optimiser writes the ranked \"domain IP\" result")
	optimizeRounds := flag.Int("optimize-rounds", 3, "TCP handshake samples per candidate; the median is used")
	optimizeTimeout := flag.Duration("optimize-timeout", 5*time.Second, "per-attempt timeout while optimising")
	optimizeConcurrency := flag.Int("optimize-concurrency", 6, "how many candidates to measure at once")
	optimizePort := flag.Int("optimize-port", 443, "port used to measure and verify candidates")
	allowPrivate := flag.Bool("allow-private", false, "allow private/loopback addresses as upstream")
	diagnosticsDir := flag.String("diagnostics-dir", "", "module directory for a one-shot diagnostics export")
	diagnosticsState := flag.String("diagnostics-state", "", "directory containing collected diagnostics snapshots")
	diagnosticsOutput := flag.String("diagnostics-output", "", "directory for the diagnostics ZIP")
	flag.Parse()

	if *diagnosticsDir != "" {
		path, err := exportDiagnostics(*diagnosticsDir, *diagnosticsState, *diagnosticsOutput)
		if err != nil {
			log.Fatal(err)
		}
		fmt.Println(path)
		return
	}

	time.Local = time.FixedZone("CST", 8*60*60)
	log.SetFlags(log.Ldate | log.Ltime)

	if *optimizeIn != "" {
		if *optimizeOut == "" {
			log.Fatal("-optimize requires -optimize-out")
		}
		if err := runOptimize(optimizeConfig{
			inPath:       *optimizeIn,
			outPath:      *optimizeOut,
			port:         *optimizePort,
			rounds:       *optimizeRounds,
			timeout:      *optimizeTimeout,
			concurrency:  *optimizeConcurrency,
			allowPrivate: *allowPrivate,
		}); err != nil {
			log.Fatalf("optimize: %v", err)
		}
		return
	}

	resolver := NewResolver()
	relay := &Relay{resolve: resolver.Resolve, invalidate: resolver.Invalidate, verbose: *verbose, allowPrivate: *allowPrivate}

	if *allowFile != "" {
		list, err := loadAllowlistFile(*allowFile)
		if err != nil {
			// Fail closed: a missing or unreadable allowlist must not silently
			// turn the relay back into an open proxy.
			log.Fatalf("read allowlist %s: %v", *allowFile, err)
		}
		relay.allowed = list
		if list.Empty() {
			log.Printf("allowlist %s has no usable entries; all domains permitted", *allowFile)
		} else {
			log.Printf("allowlist active: %d exact, %d wildcard", len(list.exact), len(list.suffixes))
		}
	} else {
		log.Printf("no allowlist given; every domain will be relayed")
	}

	if *seedFile != "" {
		seeds, err := loadSeedFile(*seedFile)
		if err != nil {
			// Seeds are an optional fallback — a missing file must not stop the
			// relay, otherwise a failed update would take GitHub access down.
			log.Printf("seed file %s unavailable (%v); continuing without static fallbacks", *seedFile, err)
		} else {
			relay.seeds = seeds
			log.Printf("static seed IPs loaded: %d domain(s)", seeds.Len())
		}
	}

	if *denyFile != "" {
		denied, err := loadDenyFile(*denyFile)
		if err != nil {
			// 拒绝列表缺失同样不能阻止启动：它是安全网，不是必要条件。
			log.Printf("deny file %s unavailable (%v); continuing without it", *denyFile, err)
		} else {
			relay.denied = denied
			log.Printf("deny list active: %d rule(s)", denied.Len())
		}
	}

	// 非优选模式：指定了 pinned 文件就完全跳过解析与探测。
	// 文件读不到时必须明确失败 —— 静默退回优选模式会违背用户的显式选择。
	if *pinnedFile != "" {
		pinned, err := loadPinnedFile(*pinnedFile)
		if err != nil {
			log.Fatalf("read pinned file %s: %v", *pinnedFile, err)
		}
		if pinned.Len() == 0 {
			log.Fatalf("pinned file %s has no usable entries", *pinnedFile)
		}
		relay.pinned = pinned
		log.Printf("non-optimal mode: %d domain(s) strictly bound to fixed addresses", pinned.Len())
	}

	// 心跳文件：进程活着且 goroutine 调度正常时才会被刷新。
	//
	// 为什么需要：实测出现过中继「进程还在、监听 socket 还在、就是不再 accept」
	// 的状态（voluntary_ctxt_switches 停在个位数，SIGCONT 也叫不醒）。
	// 这种状态下 hosts 依然指向它，所有 GitHub 域名都会转到超时，
	// 而按 PID/命令行判断「中继在跑」的检查完全看不出来。
	// 守护进程改为看这个文件的 mtime，超过 45 秒没更新就重启中继。
	if *aliveFile != "" {
		beat := func() {
			_ = os.WriteFile(*aliveFile, []byte(fmt.Sprintf("%d\n", time.Now().Unix())), 0o644)
		}
		beat()
		go func() {
			ticker := time.NewTicker(aliveInterval)
			defer ticker.Stop()
			for range ticker.C {
				beat()
			}
		}()
	}

	type listenerConfig struct {
		addr string
		port int
	}
	configs := []listenerConfig{}
	if *httpAddr != "" {
		configs = append(configs, listenerConfig{*httpAddr, 80})
	}
	if *httpsAddr != "" {
		configs = append(configs, listenerConfig{*httpsAddr, 443})
	}
	if len(configs) == 0 {
		log.Fatal("no listener configured")
	}

	// 回环地址分组：把 -http/-https 的本地地址按 vhost 展开成多个监听。
	//
	// 为什么需要：所有域名在 hosts 里都写成 127.0.0.1 时，浏览器会把它们
	// 当作同一台服务器；证书 SAN 重叠时会把 A 域名的请求直接放进已经建好的
	// B 域名的 HTTP/2 连接里。实测 Fastly 边缘对任何 SNI 都返回
	// CN=*.github.io 的证书且 SAN 含 github.com，于是 github.com 的请求可能
	// 落到 github.io / raw.githubusercontent.com 的上游，返回
	// "Fastly error: unknown domain: github.com"。
	// 给每个上游 IP 组分配独立回环地址，从根上切断这种复用。
	if *vhostFile != "" {
		locals, verr := loadVhostFile(*vhostFile)
		if verr != nil {
			log.Printf("read vhost file %s: %v (keeping a single address)", *vhostFile, verr)
		} else if len(locals) > 1 {
			base := append([]listenerConfig(nil), configs...)
			configs = configs[:0]
			for _, c := range base {
				_, port, perr := net.SplitHostPort(c.addr)
				if perr != nil {
					configs = append(configs, c)
					continue
				}
				for _, ip := range locals {
					configs = append(configs, listenerConfig{net.JoinHostPort(ip, port), c.port})
				}
			}
			log.Printf("vhost mode: %d loopback address(es)", len(locals))
		}
	}

	listeners := make([]net.Listener, 0, len(configs))
	errCh := make(chan error, len(configs))
	for index, config := range configs {
		listener, err := net.Listen("tcp", config.addr)
		if err != nil {
			// 第一个监听必须成功；其余回环地址失败只影响该地址上的域名，
			// 不该连累整个中继（否则所有域名一起不可达）。
			if index == 0 {
				for _, opened := range listeners {
					_ = opened.Close()
				}
				log.Fatalf("listen %s: %v", config.addr, err)
			}
			log.Printf("listen %s: %v (skipping this address)", config.addr, err)
			continue
		}
		listeners = append(listeners, listener)
		log.Printf("listening on %s", listener.Addr())
		go func(listener net.Listener, port int) {
			if err := relay.Serve(listener, port); err != nil {
				errCh <- err
			}
		}(listener, config.port)
	}

	signalCh := make(chan os.Signal, 1)
	signal.Notify(signalCh, syscall.SIGINT, syscall.SIGTERM)
	select {
	case sig := <-signalCh:
		log.Printf("received %s, stopping", sig)
	case err := <-errCh:
		for _, listener := range listeners {
			_ = listener.Close()
		}
		log.Fatal(err)
	}
	for _, listener := range listeners {
		_ = listener.Close()
	}
}

func (r *Relay) Serve(listener net.Listener, port int) error {
	for {
		conn, err := listener.Accept()
		if err != nil {
			if errors.Is(err, net.ErrClosed) {
				return nil
			}
			return err
		}
		go r.handleConn(conn, port)
	}
}

func (r *Relay) handleConn(client net.Conn, port int) {
	r.handle(client, port, port == 443)
}

func (r *Relay) handle(client net.Conn, port int, https bool) {
	defer client.Close()
	_ = client.SetDeadline(time.Now().Add(20 * time.Second))
	reader := bufio.NewReaderSize(client, 64*1024)

	var domain string
	var initial []byte
	var err error
	if https {
		domain, initial, err = readClientHello(reader)
	} else {
		domain, initial, err = readHTTPHost(reader)
		// Replay the HTTP headers only after selecting an upstream. Sending
		// them during a TLS probe rejects valid HTTP replies and can retry a
		// request the upstream has already handled.
		reader = bufio.NewReader(io.MultiReader(bytes.NewReader(initial), reader))
		initial = nil
	}
	if err != nil {
		r.logf("request rejected: %v", err)
		resetClose(client)
		return
	}

	// Reject anything outside the allowlist before resolving or dialling.
	// Without this the relay would forward any hostname an app asks for,
	// which makes it a general-purpose proxy on the device.
	if !r.allowed.Allows(domain) {
		r.logf("blocked %s: not in allowlist", domain)
		resetClose(client)
		return
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()

	// ---- 非优选模式：域名 -> IP 严格绑定，不解析、不探测 ----
	if r.pinned != nil {
		pinned := r.pinned.Lookup(domain)
		if len(pinned) == 0 {
			r.logf("non-optimal mode: %s has no bound address", domain)
			resetClose(client)
			return
		}
		// 不做 DNS 解析、不按测速选优：只按绑定顺序错峰竞速取第一个可用地址，
		// 候选全部来自绑定表。
		upstream, err := dialPinned(ctx, pinned, port, initial, r.allowPrivate, r.denied, domain)
		if err != nil {
			r.logf("non-optimal connect %s: %v", domain, err)
			resetClose(client)
			return
		}
		defer upstream.Close()
		_ = client.SetDeadline(time.Time{})
		_ = upstream.SetDeadline(time.Time{})
		r.logf("relay %s via %s (non-optimal)", domain, upstream.RemoteAddr())
		delivered := relayStreams(reader, client, upstream)
		if ip := upstreamIP(upstream); ip != nil && delivered >= minHealthyUpstreamBytes && !isHomepage(domain, port) {
			markGood(net.JoinHostPort(domain, strconv.Itoa(port)), ip)
		}
		return
	}

	ips, err := r.resolve(ctx, domain)
	if err != nil {
		// DoH 与 UDP 全部失败时不能让请求直接挂死：静态池是为此准备的兜底。
		if seeds := r.seeds.Lookup(domain); len(seeds) > 0 {
			r.logf("resolve %s failed (%v); falling back to %d static seed(s)", domain, err, len(seeds))
			ips = seeds
			err = nil
		}
	}
	if err != nil {
		r.logf("resolve %s: %v", domain, err)
		return
	}
	ips = r.withSeeds(ips, domain)

	upstream, err := dialUpstream(ctx, domain, ips, port, initial, r.allowPrivate, r.denied)
	if err != nil && r.invalidate != nil {
		// 关键：候选全部连不上时，缓存里的 IP 很可能已经失效。
		// 解析结果会被缓存 15s~5min（取决于上游 TTL），期间中继会一直
		// 复用这些死 IP —— 实测表现为「软重启后一两分钟能访问，
		// 几分钟后全部超时」。必须主动作废缓存并重新解析再试一次。
		r.logf("all %d candidate(s) failed for %s; invalidating DNS cache and retrying", len(ips), domain)
		r.invalidate(domain)
		if fresh, rerr := r.resolve(ctx, domain); rerr == nil {
			upstream, err = dialUpstream(ctx, domain, r.withSeeds(fresh, domain), port, initial, r.allowPrivate, r.denied)
		}
	}
	if err != nil {
		r.logf("connect %s: %v", domain, err)
		return
	}
	defer upstream.Close()

	_ = client.SetDeadline(time.Time{})
	_ = upstream.SetDeadline(time.Time{})
	r.logf("relay %s via %s", domain, upstream.RemoteAddr())
	delivered := relayStreams(reader, client, upstream)

	// 只有上游真的把数据传回来了，才承认这个节点对【这个域名】是「好节点」。
	//
	// 绝不能因为字节数少就拉黑：浏览器会随时取消请求（预加载、并发竞速、
	// 页面跳转），实测一批并发请求里大量连接只传回探测阶段读掉的 5 字节
	// TLS header 就被客户端掐断。把它们当成坏节点会误杀可用 IP，
	// 候选池耗尽后回退到全量 IP，反而选中不服务该域名的节点。
	if _upIP := upstreamIP(upstream); _upIP != nil && delivered >= minHealthyUpstreamBytes {
		markGood(domain, _upIP)
		r.logf("done %s via %s (%d bytes)", domain, _upIP, delivered)
	}
}

// withSeeds appends the static candidates after the resolved ones, deduped.
// 静态 IP 排在后面，避免污染正常解析结果；它们的价值在于 DoH 只返回一个
// 当前不可达的节点时，多几个候选让选优有回旋余地。
func (r *Relay) withSeeds(ips []net.IP, domain string) []net.IP {
	seeds := r.seeds.Lookup(domain)
	if len(seeds) == 0 {
		return ips
	}
	seen := make(map[string]bool, len(ips)+len(seeds))
	merged := make([]net.IP, 0, len(ips)+len(seeds))
	for _, ip := range ips {
		if key := ip.String(); !seen[key] {
			seen[key] = true
			merged = append(merged, ip)
		}
	}
	for _, ip := range seeds {
		if key := ip.String(); !seen[key] {
			seen[key] = true
			merged = append(merged, ip)
		}
	}
	return merged
}

// resetClose 以 TCP RST 立即断开被拒绝的连接（Linger=0），而不是正常 FIN。
// 去广告模块常把非广告域名（如 httpdns.bilivideo.com）指到 0.0.0.0，
// 而 Linux 下连 0.0.0.0 会被内核转到本机回环、落到本中继。若回 FIN 关闭，
// 某些 App 的 HTTPDNS 库会按对端正常结束去等待/重试，拖满整个超时（实测约 5s）；
// 立即 RST 会让客户端马上收到 ECONNRESET，立刻回退系统 DNS。
// 注意：只在建立上游转发前拒绝时调用；已正常双向转发的连接仍走普通 Close。
func resetClose(c net.Conn) {
	if tc, ok := c.(*net.TCPConn); ok {
		_ = tc.SetLinger(0)
	}
	_ = c.Close()
}

// upstreamIP extracts the IP from a connection's remote address.
func upstreamIP(conn net.Conn) net.IP {
	host, _, err := net.SplitHostPort(conn.RemoteAddr().String())
	if err != nil {
		return nil
	}
	return net.ParseIP(host)
}

func (r *Relay) logf(format string, args ...any) {
	if r.verbose {
		log.Printf(format, args...)
	}
}

// relayStreams pipes both directions and reports how many bytes the upstream
// actually delivered to the client. That number is what separates a node that
// merely completes a handshake from one that genuinely serves the domain.
func relayStreams(clientReader *bufio.Reader, client, upstream net.Conn) int64 {
	done := make(chan struct{}, 1)
	var toUpstream int64
	go func() {
		toUpstream, _ = io.Copy(upstream, clientReader)
		closeWrite(upstream)
		closeRead(client)
		done <- struct{}{}
	}()
	toClient, _ := io.Copy(client, upstream)
	closeWrite(client)
	closeRead(upstream)
	<-done
	_ = toUpstream
	return toClient
}

type closeWriter interface {
	CloseWrite() error
}

type closeReader interface {
	CloseRead() error
}

func closeWrite(conn net.Conn) {
	if value, ok := conn.(closeWriter); ok {
		_ = value.CloseWrite()
	}
}

func closeRead(conn net.Conn) {
	if value, ok := conn.(closeReader); ok {
		_ = value.CloseRead()
	}
}

func readHTTPHost(reader *bufio.Reader) (string, []byte, error) {
	var raw bytes.Buffer
	host := ""
	for raw.Len() <= maxHTTPHeader {
		line, err := reader.ReadString('\n')
		raw.WriteString(line)
		if raw.Len() > maxHTTPHeader {
			return "", nil, errors.New("HTTP header too large")
		}
		if err != nil {
			return "", nil, err
		}
		if len(line) >= 5 && strings.EqualFold(line[:5], "host:") {
			host = strings.TrimSpace(line[5:])
		}
		if line == "\n" || line == "\r\n" {
			break
		}
	}
	if host == "" {
		return "", nil, errors.New("missing HTTP Host header")
	}
	if strings.Count(host, ":") == 1 {
		if parsed, _, err := net.SplitHostPort(host); err == nil {
			host = parsed
		}
	}
	domain, err := normalizeDomain(host)
	if err != nil {
		return "", nil, err
	}
	return domain, raw.Bytes(), nil
}

func readClientHello(reader *bufio.Reader) (string, []byte, error) {
	var raw bytes.Buffer
	var handshake bytes.Buffer
	expectedLength := -1

	for raw.Len() < maxTLSMessage {
		header := make([]byte, 5)
		if _, err := io.ReadFull(reader, header); err != nil {
			return "", nil, err
		}
		if header[0] != 22 {
			return "", nil, errors.New("first TLS record is not a handshake")
		}
		recordLength := int(binary.BigEndian.Uint16(header[3:5]))
		if recordLength == 0 || recordLength > 32768 {
			return "", nil, errors.New("invalid TLS record length")
		}
		payload := make([]byte, recordLength)
		if _, err := io.ReadFull(reader, payload); err != nil {
			return "", nil, err
		}
		raw.Write(header)
		raw.Write(payload)
		handshake.Write(payload)

		data := handshake.Bytes()
		if len(data) < 4 {
			continue
		}
		if data[0] != 1 {
			return "", nil, errors.New("first TLS handshake is not ClientHello")
		}
		if expectedLength < 0 {
			messageLength := (int(data[1]) << 16) | (int(data[2]) << 8) | int(data[3])
			expectedLength = 4 + messageLength
			if expectedLength > maxTLSMessage {
				return "", nil, errors.New("ClientHello too large")
			}
		}
		if len(data) >= expectedLength {
			domain, err := parseClientHello(data[4:expectedLength])
			if err != nil {
				return "", nil, err
			}
			return domain, raw.Bytes(), nil
		}
	}
	return "", nil, errors.New("incomplete ClientHello")
}

func parseClientHello(body []byte) (string, error) {
	offset := 0
	readUint8 := func() (int, error) {
		if offset >= len(body) {
			return 0, io.ErrUnexpectedEOF
		}
		value := int(body[offset])
		offset++
		return value, nil
	}
	readUint16 := func() (int, error) {
		if offset+2 > len(body) {
			return 0, io.ErrUnexpectedEOF
		}
		value := int(binary.BigEndian.Uint16(body[offset : offset+2]))
		offset += 2
		return value, nil
	}
	skip := func(length int) error {
		if length < 0 || offset+length > len(body) {
			return io.ErrUnexpectedEOF
		}
		offset += length
		return nil
	}

	if _, err := readUint16(); err != nil { // legacy_version
		return "", err
	}
	if err := skip(32); err != nil { // random
		return "", err
	}
	sessionLength, err := readUint8()
	if err != nil {
		return "", err
	}
	if err := skip(sessionLength); err != nil {
		return "", err
	}
	cipherLength, err := readUint16()
	if err != nil {
		return "", err
	}
	if err := skip(cipherLength); err != nil {
		return "", err
	}
	compressionLength, err := readUint8()
	if err != nil {
		return "", err
	}
	if err := skip(compressionLength); err != nil {
		return "", err
	}
	extensionsLength, err := readUint16()
	if err != nil {
		return "", err
	}
	if offset+extensionsLength != len(body) {
		return "", errors.New("invalid ClientHello extensions length")
	}

	for offset < len(body) {
		extensionType, err := readUint16()
		if err != nil {
			return "", err
		}
		extensionLength, err := readUint16()
		if err != nil {
			return "", err
		}
		if extensionLength < 0 || offset+extensionLength > len(body) {
			return "", io.ErrUnexpectedEOF
		}
		if extensionType != 0 {
			offset += extensionLength
			continue
		}
		extension := body[offset : offset+extensionLength]
		offset += extensionLength
		if len(extension) < 5 {
			return "", errors.New("invalid SNI extension")
		}
		listLength := int(binary.BigEndian.Uint16(extension[:2]))
		if listLength+2 != len(extension) || extension[2] != 0 {
			return "", errors.New("unsupported SNI server name list")
		}
		nameLength := int(binary.BigEndian.Uint16(extension[3:5]))
		if nameLength == 0 || nameLength+5 != len(extension) {
			return "", errors.New("invalid SNI hostname length")
		}
		return normalizeDomain(string(extension[5:]))
	}
	return "", errors.New("TLS ClientHello has no SNI hostname")
}

func normalizeDomain(value string) (string, error) {
	value = strings.TrimSuffix(strings.ToLower(strings.TrimSpace(value)), ".")
	if value == "" || len(value) > 253 || net.ParseIP(value) != nil {
		return "", errors.New("invalid hostname")
	}
	for _, label := range strings.Split(value, ".") {
		if len(label) == 0 || len(label) > 63 || label[0] == '-' || label[len(label)-1] == '-' {
			return "", errors.New("invalid hostname label")
		}
		for _, char := range label {
			if (char < 'a' || char > 'z') && (char < '0' || char > '9') && char != '-' {
				return "", errors.New("unsupported hostname character")
			}
		}
	}
	return value, nil
}

func dialIPs(ctx context.Context, ips []net.IP, port int, allowPrivate bool) (net.Conn, error) {
	return dialUpstream(ctx, "", ips, port, nil, allowPrivate, nil)
}

// Try recently successful addresses first and recent failures last.
func orderPinnedCandidates(healthKey string, ips []net.IP) []net.IP {
	preferred := make([]net.IP, 0, len(ips))
	rest := make([]net.IP, 0, len(ips))
	failed := make([]net.IP, 0, len(ips))
	for _, ip := range ips {
		switch {
		case isBlacklisted(healthKey, ip):
			failed = append(failed, ip)
		case isKnownGood(healthKey, ip):
			preferred = append(preferred, ip)
		default:
			rest = append(rest, ip)
		}
	}
	return append(append(preferred, rest...), failed...)
}

// dialPinned 在非优选模式下从绑定表里找出第一个可用地址。
// 候选按绑定顺序错峰启动（第 i 个延后 i*pinnedStaggerDelay）：
// 前一个地址先探，只有它还没成功才轮到下一个，既保留绑定顺序的优先级，
// 又避免「前两个地址都卡满超时、后面的好地址根本没机会试」——
// 实测 11 个候选逐个串行试，2.5s × 4 就把 10s 预算耗光了。
func dialPinned(ctx context.Context, ips []net.IP, port int, initial []byte, allowPrivate bool, denied *DeniedIPs, domain string) (net.Conn, error) {
	ctx, cancel := context.WithTimeout(ctx, pinnedDialBudget)
	defer cancel()
	healthKey := net.JoinHostPort(domain, strconv.Itoa(port))
	homepage := isHomepage(domain, port)
	stagger := pinnedStaggerDelay
	if homepage {
		stagger = 200 * time.Millisecond
	}

	candidates := make([]net.IP, 0, len(ips))
	for _, ip := range orderPinnedCandidates(healthKey, ips) {
		if !validUpstreamIP(ip, allowPrivate) {
			continue
		}
		if denied.Denies(domain, ip.String()) {
			continue
		}
		candidates = append(candidates, ip)
	}
	if len(candidates) == 0 {
		return nil, errors.New("no bound address usable")
	}

	raceCtx, cancelRace := context.WithCancel(ctx)
	defer cancelRace()

	results := make(chan upstreamAttempt, len(candidates))
	for index, ip := range candidates {
		go func(index int, ip net.IP) {
			if index > 0 {
				timer := time.NewTimer(time.Duration(index) * stagger)
				select {
				case <-timer.C:
				case <-raceCtx.Done():
					timer.Stop()
					results <- upstreamAttempt{ip: ip, err: raceCtx.Err()}
					return
				}
			}
			// 关键：不能只判断 TCP 是否连上。
			// 本网络对 GitHub 的封锁会从「屏蔽 IP」升级成「阻断 TLS 握手」：
			// TCP 三次握手照常完成，客户端发完 ClientHello 后上游一个字节都不回，
			// 或者只回 ServerHello 就掐断后续 flight。probeUpstream 会读完
			// 服务端握手 flight，每个地址的探测共用次级预算。
			if homepage {
				if err := verifyHomepageCandidate(raceCtx, healthKey, ip); err != nil {
					results <- upstreamAttempt{ip: ip, err: err}
					return
				}
			}
			attemptCtx, cancelAttempt := context.WithTimeout(raceCtx, pinnedAttemptTimeout)
			conn, err := probeUpstream(attemptCtx, ip, port, initial)
			cancelAttempt()
			results <- upstreamAttempt{conn: conn, ip: ip, err: err}
		}(index, ip)
	}

	var lastErr error
	pending := len(candidates)
	for pending > 0 {
		select {
		case result := <-results:
			pending--
			if result.err == nil {
				cancelRace()
				go drainAttempts(results, pending)
				return result.conn, nil
			}
			// 竞速被取消（别的地址已成功 / 总预算用完）导致的失败不算地址的错，
			// 不能拉黑；只有地址自己探测失败才拉黑。
			if raceCtx.Err() == nil {
				if ctx.Err() == nil {
					blacklist(healthKey, result.ip)
				}
				lastErr = fmt.Errorf("%s: %w", result.ip, result.err)
			} else if lastErr == nil {
				lastErr = result.err
			}
		case <-ctx.Done():
			cancelRace()
			if lastErr == nil {
				lastErr = ctx.Err()
			}
			go drainAttempts(results, pending)
			return nil, lastErr
		}
	}
	if lastErr == nil {
		lastErr = errors.New("no bound address usable")
	}
	return nil, lastErr
}

// dialUpstream races several candidate addresses and only accepts a connection
// that answers with a valid TLS handshake record. Some GitHub edge addresses
// complete the TCP handshake and then never reply, and others reply with a TLS
// alert because they do not serve the requested hostname — a plain dial would
// treat both as success.
//
// domain 用于按域名隔离好/坏节点记录，详见 ipKey 的注释。
func dialUpstream(ctx context.Context, domain string, ips []net.IP, port int, initial []byte, allowPrivate bool, denied *DeniedIPs) (net.Conn, error) {
	candidates := []net.IP{}
	for _, ip := range ips {
		if !validUpstreamIP(ip, allowPrivate) {
			continue
		}
		// 静态拒绝列表优先于一切：即使这个 IP 探测能通过也不能用。
		// 见 DeniedIPs 的注释 —— Fastly 边缘在 TLS 层无法分辨，只能静态排除。
		if denied.Denies(domain, ip.String()) {
			continue
		}
		if isBlacklisted(domain, ip) {
			continue
		}
		candidates = append(candidates, ip)
	}
	if len(candidates) == 0 {
		// 候选全被拉黑时回退到「全部有效 IP」，但仍然不能放行静态拒绝列表里的地址。
		for _, ip := range ips {
			if validUpstreamIP(ip, allowPrivate) && !denied.Denies(domain, ip.String()) {
				candidates = append(candidates, ip)
			}
		}
	}
	if len(candidates) == 0 {
		return nil, errors.New("no usable public IPv4 address")
	}
	sort.SliceStable(candidates, func(i, j int) bool {
		return isKnownGood(domain, candidates[i]) && !isKnownGood(domain, candidates[j])
	})
	if len(candidates) > maxUpstreamCandidates {
		candidates = candidates[:maxUpstreamCandidates]
	}

	raceCtx, cancel := context.WithCancel(ctx)
	defer cancel()

	results := make(chan upstreamAttempt, len(candidates))
	for _, ip := range candidates {
		go func(ip net.IP) {
			conn, err := probeUpstream(raceCtx, ip, port, initial)
			results <- upstreamAttempt{conn: conn, ip: ip, err: err}
		}(ip)
	}

	var lastErr error
	for range candidates {
		select {
		case result := <-results:
			if result.err == nil {
				cancel()
				go drainAttempts(results, len(candidates)-1)
				// 注意：这里绝不能 markGood。
				// 探测只证明「这个节点会回 TLS Handshake」，不证明它能把
				// 完整响应传回来。之前在这里打标记，导致一个能握手但不返回
				// 数据的节点被永久优先复用，所有浏览器都跟着卡死。
				// 真正的「好 IP」标记由 handle 在确认双向数据流通后完成。
				return result.conn, nil
			}
			// 只有「探测阶段就失败」才拉黑：连不上、超时、回 TLS alert。
			// 转发阶段的数据量不足以判定节点好坏（浏览器随时会取消请求）。
			blacklist(domain, result.ip)
			lastErr = fmt.Errorf("%s: %w", result.ip, result.err)
		case <-raceCtx.Done():
			if lastErr == nil {
				lastErr = raceCtx.Err()
			}
			return nil, lastErr
		}
	}
	if lastErr == nil {
		lastErr = errors.New("all upstream addresses failed")
	}
	return nil, lastErr
}

type upstreamAttempt struct {
	conn net.Conn
	ip   net.IP
	err  error
}

// errTLSAlert 表示该节点明确拒绝服务请求的域名（回了 TLS alert）。
// 这类节点必须拉黑：它 TCP 正常、有首字节响应，但会把请求打到错误的边缘，
// 让浏览器看到 "Whoa there! You have sent an invalid request."。
var errTLSAlert = errors.New("upstream returned TLS alert (node does not serve this hostname)")

// probeUpstream dials one candidate and, for TLS, reads the server's handshake
// flight before handing the connection to the client.
//
// 只读 1 个字节就判定成功是不够的：GitHub 的任何边缘节点收到 ClientHello
// 都会立刻回一个字节 —— 包括「我不服务这个域名」的 TLS alert（ContentType
// 0x15）。实测这会让 api.github.com 的节点被当成 github.com 的可用节点，
// 浏览器拿到 "Whoa there! You have sent an invalid request."。
// 单独收到 Handshake(0x16) 的头也可能在内容到达前断线。
//
// 只读完 ServerHello 就放行同样不够：本网络的封锁会在 ServerHello 之后掐断
// 后续 flight（证书 / Finished 一个字节都不给），中继日志显示「已转发」，
// 浏览器却在等剩余握手数据，表现为反复超时。这里把后续记录也读进缓冲
// （prefixedConn 会原样回放给客户端），读不全就判失败并拉黑该地址。
func probeUpstream(ctx context.Context, ip net.IP, port int, initial []byte) (net.Conn, error) {
	address := net.JoinHostPort(ip.String(), strconv.Itoa(port))
	dialer := &net.Dialer{Timeout: 5 * time.Second, KeepAlive: 30 * time.Second}
	conn, err := dialer.DialContext(ctx, "tcp", address)
	if err != nil {
		return nil, err
	}
	if len(initial) == 0 {
		return conn, nil
	}
	firstDeadline := time.Now().Add(upstreamFirstByteTimeout)
	if limit, ok := ctx.Deadline(); ok && limit.Before(firstDeadline) {
		firstDeadline = limit
	}
	_ = conn.SetDeadline(firstDeadline)
	if _, err = conn.Write(initial); err != nil {
		conn.Close()
		return nil, err
	}

	// 读满 TLS record header（5 字节）而不是只看首字节
	head := make([]byte, tlsRecordHeaderLen)
	if _, err = io.ReadFull(conn, head); err != nil {
		conn.Close()
		return nil, fmt.Errorf("no response within %s", upstreamFirstByteTimeout)
	}

	if head[0] == tlsContentTypeAlert {
		conn.Close()
		return nil, errTLSAlert
	}
	if head[0] != tlsContentTypeHandshake {
		conn.Close()
		return nil, fmt.Errorf("unexpected TLS content type 0x%02x", head[0])
	}

	length := int(binary.BigEndian.Uint16(head[3:5]))
	if head[1] != 3 || length == 0 || length > 16*1024 {
		conn.Close()
		return nil, errors.New("invalid upstream TLS handshake record")
	}
	record := append(head, make([]byte, length)...)
	if _, err = io.ReadFull(conn, record[len(head):]); err != nil {
		conn.Close()
		return nil, fmt.Errorf("incomplete upstream TLS handshake record: %w", err)
	}
	buffered := record

	// 解析 ServerHello：判断是否 TLS 1.3、是否会话恢复、是否 HelloRetryRequest。
	// 解析不了（不是 ServerHello）就退回最保守的「读满字节阈值」策略。
	hello := record[tlsRecordHeaderLen:]
	if isHelloRetryRequest(hello) {
		// HRR 本身就是服务端的有效响应，客户端会据此重发 ClientHello。
		_ = conn.SetDeadline(time.Time{})
		return &prefixedConn{Conn: conn, pending: buffered}, nil
	}
	tls13, resumed := parseServerHello(hello)

	flightDeadline := time.Now().Add(probeFlightTimeout)
	if limit, ok := ctx.Deadline(); ok && limit.Before(flightDeadline) {
		flightDeadline = limit
	}
	meaningful := len(record)
	seenCCS := false
	gotAppData := false
	sawEncryptedAfterCCS := false
	var plaintextHandshake []byte

	next := make([]byte, tlsRecordHeaderLen)
	nextGot := 0
	for {
		if meaningful >= probeMinFlightBytes {
			break
		}
		// 单次读等待取「静默间隔」与「flight 总窗口」的较小者。
		// 静默间隔到了不代表失败：还没凑够字节且总窗口没到就继续等下一段。
		quiet := time.Now().Add(probeQuietGap)
		if flightDeadline.Before(quiet) {
			quiet = flightDeadline
		}
		_ = conn.SetReadDeadline(quiet)
		n, rerr := conn.Read(next[nextGot:])
		nextGot += n
		if rerr != nil {
			if ne, ok := rerr.(net.Error); ok && ne.Timeout() {
				if acceptIncompleteFlight(tls13, resumed, seenCCS, gotAppData, sawEncryptedAfterCCS, meaningful, true) {
					break
				}
				if time.Now().Before(flightDeadline) {
					continue
				}
				conn.Close()
				return nil, fmt.Errorf("incomplete upstream TLS handshake (%d bytes)", meaningful)
			}
			conn.Close()
			return nil, fmt.Errorf("upstream closed during TLS handshake (%d bytes): %w", meaningful, rerr)
		}
		if nextGot < tlsRecordHeaderLen {
			continue
		}
		if next[0] == tlsContentTypeAlert {
			conn.Close()
			return nil, errTLSAlert
		}
		switch next[0] {
		case tlsContentTypeHandshake, 0x14, 0x17: // handshake / change_cipher_spec / application_data
		default:
			conn.Close()
			return nil, fmt.Errorf("unexpected TLS content type 0x%02x", next[0])
		}
		nextLen := int(binary.BigEndian.Uint16(next[3:5]))
		if next[1] != 3 || nextLen > 16*1024+2048 {
			conn.Close()
			return nil, errors.New("invalid upstream TLS handshake record")
		}
		nextRecord := make([]byte, tlsRecordHeaderLen+nextLen)
		copy(nextRecord, next)
		nextGot = 0
		if err = readFullBefore(conn, nextRecord[tlsRecordHeaderLen:], flightDeadline); err != nil {
			conn.Close()
			return nil, fmt.Errorf("incomplete upstream TLS handshake record: %w", err)
		}
		buffered = append(buffered, nextRecord...)
		switch next[0] {
		case 0x14: // ChangeCipherSpec
			seenCCS = true
		case 0x17: // TLS 1.3 加密 flight（或 TLS 1.2 加密 Finished）
			if seenCCS {
				gotAppData = true
				if !tls13 {
					sawEncryptedAfterCCS = true
				}
			}
			meaningful += len(nextRecord)
		case tlsContentTypeHandshake:
			if seenCCS {
				// CCS 之后的 0x16 是加密记录（TLS 1.2 Finished）
				gotAppData = true
				if !tls13 {
					sawEncryptedAfterCCS = true
				}
			} else if !tls13 {
				plaintextHandshake = append(plaintextHandshake, nextRecord[tlsRecordHeaderLen:]...)
				if handshakeDone(plaintextHandshake) {
					// TLS 1.2 明文 ServerHelloDone，服务端 flight 到此结束
					_ = conn.SetDeadline(time.Time{})
					return &prefixedConn{Conn: conn, pending: buffered}, nil
				}
			}
			meaningful += len(nextRecord)
		}
		if acceptIncompleteFlight(tls13, resumed, seenCCS, gotAppData, sawEncryptedAfterCCS, meaningful, false) && meaningful < probeMinFlightBytes {
			// 已收到完整 flight 的小会话（TLS 1.2 加密 Finished / TLS 1.3 会话恢复），无需再等静默。
			break
		}
	}
	if meaningful < probeMinFlightBytes && !acceptIncompleteFlight(tls13, resumed, seenCCS, gotAppData, sawEncryptedAfterCCS, meaningful, true) {
		conn.Close()
		return nil, fmt.Errorf("incomplete upstream TLS handshake (%d bytes)", meaningful)
	}
	_ = conn.SetDeadline(time.Time{})
	return &prefixedConn{Conn: conn, pending: buffered}, nil
}

// acceptIncompleteFlight 判断「还没凑够 probeMinFlightBytes 的 flight」是否可以放行。
// 只对能确认服务端已经发完的情形返回 true：
//   - TLS 1.2 会话恢复/简短握手：CCS 之后的加密 Finished 已完整收到；
//   - TLS 1.3 会话恢复：ServerHello 带 pre_shared_key，CCS 后已收到加密记录且字节数够；
//   - 静默后（quiet=true）的 TLS 1.3 普通握手：已收到至少一个加密记录且字节数
//     达到 probeMinQuietBytes。
func acceptIncompleteFlight(tls13, resumed, seenCCS, gotAppData, sawEncryptedAfterCCS bool, meaningful int, quiet bool) bool {
	if !tls13 && sawEncryptedAfterCCS {
		return true
	}
	if !seenCCS || !gotAppData {
		return false
	}
	if resumed {
		return meaningful >= probeMinResumeBytes
	}
	if tls13 && quiet {
		return meaningful >= probeMinQuietBytes
	}
	return false
}

// handshakeDone 在 TLS 1.2 明文握手消息流里查找 ServerHelloDone（类型 14）。
// 不完整的尾部消息留在缓冲里等下一个 record 拼接。
func handshakeDone(buf []byte) bool {
	for len(buf) >= 4 {
		msgLen := int(buf[1])<<16 | int(buf[2])<<8 | int(buf[3])
		if buf[0] == 14 {
			return true
		}
		if len(buf) < 4+msgLen {
			return false
		}
		buf = buf[4+msgLen:]
	}
	return false
}

// hrrRandom 是 TLS 1.3 HelloRetryRequest 在 ServerHello.random 里使用的固定值
// （SHA-256("HelloRetryRequest")）。
var hrrRandom = [32]byte{
	0xcf, 0x21, 0xad, 0x74, 0xe5, 0x9a, 0x61, 0x11, 0xbe, 0x1d, 0x8c, 0x02, 0x1e, 0x65, 0xb8, 0x91,
	0xc2, 0xa2, 0x11, 0x16, 0x7a, 0xbb, 0x8c, 0x5e, 0x07, 0x9e, 0x09, 0xe2, 0xc8, 0xa8, 0x33, 0x9c,
}

func isHelloRetryRequest(body []byte) bool {
	if len(body) < 4+2+32 || body[0] != 0x02 {
		return false
	}
	return bytes.Equal(body[4+2:4+2+32], hrrRandom[:])
}

// parseServerHello 从 ServerHello 记录负载里解析出：
//   - tls13：supported_versions 扩展选中 0x0304；
//   - resumed：带 pre_shared_key 扩展（会话恢复，服务端 flight 很小）。
func parseServerHello(body []byte) (tls13, resumed bool) {
	if len(body) < 4 || body[0] != 0x02 {
		return false, false
	}
	msgLen := int(body[1])<<16 | int(body[2])<<8 | int(body[3])
	if msgLen > len(body)-4 {
		msgLen = len(body) - 4
	}
	b := body[4 : 4+msgLen]
	if len(b) < 2+32+1 {
		return false, false
	}
	off := 2 + 32
	sidLen := int(b[off])
	off += 1 + sidLen
	if len(b) < off+3 {
		return false, false
	}
	off += 3 // cipher_suite(2) + compression(1)
	if len(b) < off+2 {
		return false, false
	}
	extLen := int(binary.BigEndian.Uint16(b[off : off+2]))
	off += 2
	end := off + extLen
	if end > len(b) {
		end = len(b)
	}
	for off+4 <= end {
		extType := binary.BigEndian.Uint16(b[off : off+2])
		l := int(binary.BigEndian.Uint16(b[off+2 : off+4]))
		off += 4
		if off+l > end {
			break
		}
		switch extType {
		case 0x002b: // supported_versions
			if l >= 2 && binary.BigEndian.Uint16(b[off:off+2]) == 0x0304 {
				tls13 = true
			}
		case 0x0029: // pre_shared_key
			resumed = true
		}
		off += l
	}
	return tls13, resumed
}

// readFullBefore 读满 buf。中途遇到读超时会继续重试，直到 deadline 过期；
// 用于握手 flight 的记录体：慢链路上一条记录可能分多次才到齐。
func readFullBefore(conn net.Conn, buf []byte, deadline time.Time) error {
	got := 0
	for got < len(buf) {
		if !time.Now().Before(deadline) {
			return fmt.Errorf("no data within flight window (%d/%d bytes)", got, len(buf))
		}
		_ = conn.SetReadDeadline(deadline)
		n, err := conn.Read(buf[got:])
		got += n
		if err != nil && got < len(buf) {
			if ne, ok := err.(net.Error); ok && ne.Timeout() {
				continue
			}
			return err
		}
	}
	return nil
}

func drainAttempts(results <-chan upstreamAttempt, remaining int) {
	for i := 0; i < remaining; i++ {
		result := <-results
		if result.conn != nil {
			result.conn.Close()
		}
	}
}

// prefixedConn replays bytes that were already consumed while probing.
//
// 刻意不实现 WriteTo：实测验证过，嵌入 net.Conn 接口只会提升接口方法
// （不含 WriteTo），io.Copy 本来就走 Read 路径，pending 不会丢。
// 而显式实现 WriteTo 反而会把转发切到 TCPConn 的 splice 路径，
// 实测导致客户端收到非法 TLS 数据（curl 报 "invalid library"）。
// 所以保持只有 Read 的最小实现。
type prefixedConn struct {
	net.Conn
	pending []byte
}

func (c *prefixedConn) Read(p []byte) (int, error) {
	if len(c.pending) > 0 {
		n := copy(p, c.pending)
		c.pending = c.pending[n:]
		return n, nil
	}
	return c.Conn.Read(p)
}

func (c *prefixedConn) CloseWrite() error {
	if value, ok := c.Conn.(closeWriter); ok {
		return value.CloseWrite()
	}
	return nil
}

func (c *prefixedConn) CloseRead() error {
	if value, ok := c.Conn.(closeReader); ok {
		return value.CloseRead()
	}
	return nil
}

// 好/坏节点记录必须【按域名隔离】。
// 实测踩坑：全局按 IP 记录时，avatars.githubusercontent.com 的好节点
// (185.199.111.133) 会被 github.com 的候选池优先采用 —— 而它根本不服务
// github.com，浏览器直接拿到 Fastly 的 "unknown domain" 错误页。
var (
	blacklistMu sync.Mutex
	badIPs      = map[string]time.Time{}
	goodIPs     = map[string]time.Time{}
)

func ipKey(domain string, ip net.IP) string {
	return domain + "|" + ip.String()
}

func blacklist(domain string, ip net.IP) {
	blacklistMu.Lock()
	defer blacklistMu.Unlock()
	key := ipKey(domain, ip)
	badIPs[key] = time.Now().Add(badIPDuration)
	delete(goodIPs, key)
}

func markGood(domain string, ip net.IP) {
	blacklistMu.Lock()
	defer blacklistMu.Unlock()
	key := ipKey(domain, ip)
	duration := goodIPDuration
	if domain == "github.com:443" {
		duration = 30 * time.Second
	}
	goodIPs[key] = time.Now().Add(duration)
	delete(badIPs, key)
}

func isBlacklisted(domain string, ip net.IP) bool {
	blacklistMu.Lock()
	defer blacklistMu.Unlock()
	key := ipKey(domain, ip)
	if expires, ok := badIPs[key]; ok {
		if time.Now().Before(expires) {
			return true
		}
		delete(badIPs, key)
	}
	return false
}

func isKnownGood(domain string, ip net.IP) bool {
	blacklistMu.Lock()
	defer blacklistMu.Unlock()
	key := ipKey(domain, ip)
	if expires, ok := goodIPs[key]; ok {
		if time.Now().Before(expires) {
			return true
		}
		delete(goodIPs, key)
	}
	return false
}

func validUpstreamIP(ip net.IP, allowPrivate bool) bool {
	if ip == nil || ip.To4() == nil {
		return false
	}
	if allowPrivate {
		return true
	}
	return ip.IsGlobalUnicast() && !ip.IsPrivate() && !ip.IsLoopback() && !ip.IsLinkLocalUnicast() && !ip.IsUnspecified()
}

type cacheEntry struct {
	ips     []net.IP
	expires time.Time
}

type queryResult struct {
	ips []net.IP
	ttl uint32
	err error
}

type Resolver struct {
	providers  []*dohProvider
	udpServers []string
	mu         sync.Mutex
	cache      map[string]cacheEntry
}

func NewResolver() *Resolver {
	return &Resolver{
		providers: []*dohProvider{
			newDoHProvider("https://cloudflare-dns.com/dns-query", "1.1.1.1:443", "cloudflare-dns.com"),
			newDoHProvider("https://dns.google/dns-query", "8.8.8.8:443", "dns.google"),
			newDoHProvider("https://dns.alidns.com/dns-query", "223.5.5.5:443", "dns.alidns.com"),
			newDoHProvider("https://doh.pub/dns-query", "119.29.29.29:443", "doh.pub"),
		},
		udpServers: []string{"223.5.5.5:53", "119.29.29.29:53", "1.1.1.1:53"},
		cache:      make(map[string]cacheEntry),
	}
}

func (r *Resolver) Resolve(ctx context.Context, domain string) ([]net.IP, error) {
	r.mu.Lock()
	if entry, ok := r.cache[domain]; ok && time.Now().Before(entry.expires) {
		ips := append([]net.IP(nil), entry.ips...)
		r.mu.Unlock()
		if len(ips) == 0 {
			return nil, errors.New("recent DNS lookup failed")
		}
		return ips, nil
	}
	r.mu.Unlock()

	ctx, cancel := context.WithTimeout(ctx, 12*time.Second)
	defer cancel()

	// DoH 与 UDP DNS 全部并行发起。
	// 原实现先等所有 DoH 失败才回退 UDP，在 DoH 被阻断的网络里每次首解析
	// 要空等 8 秒以上；并行后首个可用结果即可返回。
	total := len(r.providers) + len(r.udpServers)
	results := make(chan queryResult, total)

	for _, provider := range r.providers {
		go func(provider *dohProvider) {
			ips, ttl, err := provider.query(ctx, domain)
			if err != nil {
				err = fmt.Errorf("%s: %w", provider.url, err)
			}
			results <- queryResult{ips: ips, ttl: ttl, err: err}
		}(provider)
	}
	for _, server := range r.udpServers {
		go func(server string) {
			ips, ttl, err := queryUDP(ctx, server, domain)
			if err != nil {
				err = fmt.Errorf("UDP %s: %w", server, err)
			}
			results <- queryResult{ips: ips, ttl: ttl, err: err}
		}(server)
	}

	failures := []error{}
	merged := []net.IP{}
	seen := map[string]bool{}
	bestTTL := uint32(0)
	pending := total

	// 拿到首批结果后给一个很短的宽限窗口，让其余源补充候选 IP，
	// 然后立即返回——不为了凑齐所有源而等待慢源或超时源。
	grace := time.NewTimer(time.Hour)
	defer grace.Stop()
	graceActive := false

	for pending > 0 {
		select {
		case result := <-results:
			pending--
			if result.err != nil || len(result.ips) == 0 {
				if result.err != nil {
					failures = append(failures, result.err)
				}
				continue
			}
			if result.ttl > bestTTL {
				bestTTL = result.ttl
			}
			added := false
			for _, ip := range result.ips {
				key := ip.String()
				if !seen[key] {
					seen[key] = true
					merged = append(merged, ip)
					added = true
				}
			}
			if added && !graceActive {
				graceActive = true
				grace.Reset(resolveGraceWindow)
			}
		case <-grace.C:
			if len(merged) > 0 {
				return r.cacheSuccess(domain, merged, bestTTL), nil
			}
		case <-ctx.Done():
			if len(merged) > 0 {
				return r.cacheSuccess(domain, merged, bestTTL), nil
			}
			r.cacheFailure(domain)
			return nil, errors.Join(append(failures, ctx.Err())...)
		}
	}

	if len(merged) > 0 {
		return r.cacheSuccess(domain, merged, bestTTL), nil
	}

	r.cacheFailure(domain)
	return nil, errors.Join(failures...)
}

func (r *Resolver) cacheSuccess(domain string, ips []net.IP, ttlSeconds uint32) []net.IP {
	ttl := time.Duration(ttlSeconds) * time.Second
	if ttl < 15*time.Second {
		ttl = 15 * time.Second
	}
	if ttl > 5*time.Minute {
		ttl = 5 * time.Minute
	}
	cached := append([]net.IP(nil), ips...)
	r.mu.Lock()
	r.cache[domain] = cacheEntry{ips: cached, expires: time.Now().Add(ttl)}
	r.mu.Unlock()
	return ips
}

func (r *Resolver) cacheFailure(domain string) {
	r.mu.Lock()
	r.cache[domain] = cacheEntry{expires: time.Now().Add(5 * time.Second)}
	r.mu.Unlock()
}

// Invalidate drops a cached resolution so the next lookup hits the network.
//
// 缓存里的 IP 可能已经失效（节点下线、链路波动），但 TTL 还没到。
// 没有这个方法时中继会一直复用死 IP 直到 TTL 到期 —— 实测表现为
// 「刚启动能访问，几分钟后全部超时」。
func (r *Resolver) Invalidate(domain string) {
	r.mu.Lock()
	delete(r.cache, domain)
	r.mu.Unlock()
}

type dohProvider struct {
	url    string
	client *http.Client
}

func newDoHProvider(url, bootstrapAddress, serverName string) *dohProvider {
	dialer := &net.Dialer{Timeout: 4 * time.Second, KeepAlive: 30 * time.Second}
	transport := &http.Transport{
		DialContext: func(ctx context.Context, network, _ string) (net.Conn, error) {
			return dialer.DialContext(ctx, network, bootstrapAddress)
		},
		TLSClientConfig:     &tls.Config{ServerName: serverName, MinVersion: tls.VersionTLS12},
		ForceAttemptHTTP2:   true,
		MaxIdleConns:        16,
		IdleConnTimeout:     60 * time.Second,
		TLSHandshakeTimeout: 3 * time.Second,
	}
	return &dohProvider{
		url:    url,
		client: &http.Client{Transport: transport, Timeout: 4 * time.Second},
	}
}

func (p *dohProvider) query(ctx context.Context, domain string) ([]net.IP, uint32, error) {
	id := make([]byte, 2)
	if _, err := rand.Read(id); err != nil {
		return nil, 0, err
	}
	queryID := binary.BigEndian.Uint16(id)
	message, err := buildDNSQuery(queryID, domain)
	if err != nil {
		return nil, 0, err
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodPost, p.url, bytes.NewReader(message))
	if err != nil {
		return nil, 0, err
	}
	request.Header.Set("Content-Type", "application/dns-message")
	request.Header.Set("Accept", "application/dns-message")
	response, err := p.client.Do(request)
	if err != nil {
		return nil, 0, err
	}
	defer response.Body.Close()
	if response.StatusCode != http.StatusOK {
		return nil, 0, fmt.Errorf("DoH status %s", response.Status)
	}
	body, err := io.ReadAll(io.LimitReader(response.Body, 64*1024))
	if err != nil {
		return nil, 0, err
	}
	return parseDNSResponse(queryID, body)
}

func queryUDP(ctx context.Context, address, domain string) ([]net.IP, uint32, error) {
	id := make([]byte, 2)
	if _, err := rand.Read(id); err != nil {
		return nil, 0, err
	}
	queryID := binary.BigEndian.Uint16(id)
	message, err := buildDNSQuery(queryID, domain)
	if err != nil {
		return nil, 0, err
	}

	dialer := &net.Dialer{Timeout: 3 * time.Second}
	conn, err := dialer.DialContext(ctx, "udp", address)
	if err != nil {
		return nil, 0, err
	}
	defer conn.Close()
	deadline := time.Now().Add(3 * time.Second)
	if contextDeadline, ok := ctx.Deadline(); ok && contextDeadline.Before(deadline) {
		deadline = contextDeadline
	}
	_ = conn.SetDeadline(deadline)
	if _, err := conn.Write(message); err != nil {
		return nil, 0, err
	}
	response := make([]byte, 4096)
	count, err := conn.Read(response)
	if err != nil {
		return nil, 0, err
	}
	return parseDNSResponse(queryID, response[:count])
}

func buildDNSQuery(id uint16, domain string) ([]byte, error) {
	if _, err := normalizeDomain(domain); err != nil {
		return nil, err
	}
	message := make([]byte, 12)
	binary.BigEndian.PutUint16(message[0:2], id)
	binary.BigEndian.PutUint16(message[2:4], 0x0100)
	binary.BigEndian.PutUint16(message[4:6], 1)
	for _, label := range strings.Split(domain, ".") {
		message = append(message, byte(len(label)))
		message = append(message, label...)
	}
	message = append(message, 0, 0, 1, 0, 1)
	return message, nil
}

func parseDNSResponse(id uint16, message []byte) ([]net.IP, uint32, error) {
	if len(message) < 12 || binary.BigEndian.Uint16(message[0:2]) != id {
		return nil, 0, errors.New("invalid DNS response ID")
	}
	flags := binary.BigEndian.Uint16(message[2:4])
	if flags&0x8000 == 0 || flags&0x0200 != 0 || flags&0x000f != 0 {
		return nil, 0, errors.New("unsuccessful DNS response")
	}
	questions := int(binary.BigEndian.Uint16(message[4:6]))
	answers := int(binary.BigEndian.Uint16(message[6:8]))
	offset := 12
	var err error
	for index := 0; index < questions; index++ {
		offset, err = skipDNSName(message, offset)
		if err != nil || offset+4 > len(message) {
			return nil, 0, errors.New("invalid DNS question")
		}
		offset += 4
	}

	ips := []net.IP{}
	minimumTTL := uint32(300)
	for index := 0; index < answers; index++ {
		offset, err = skipDNSName(message, offset)
		if err != nil || offset+10 > len(message) {
			return nil, 0, errors.New("invalid DNS answer")
		}
		recordType := binary.BigEndian.Uint16(message[offset : offset+2])
		class := binary.BigEndian.Uint16(message[offset+2 : offset+4])
		ttl := binary.BigEndian.Uint32(message[offset+4 : offset+8])
		dataLength := int(binary.BigEndian.Uint16(message[offset+8 : offset+10]))
		offset += 10
		if dataLength < 0 || offset+dataLength > len(message) {
			return nil, 0, errors.New("invalid DNS answer data")
		}
		if recordType == 1 && class == 1 && dataLength == net.IPv4len {
			ip := net.IP(append([]byte(nil), message[offset:offset+4]...))
			if validUpstreamIP(ip, false) {
				ips = append(ips, ip)
				if ttl < minimumTTL {
					minimumTTL = ttl
				}
			}
		}
		offset += dataLength
	}
	if len(ips) == 0 {
		return nil, 0, errors.New("DNS response has no usable public IPv4 address")
	}
	return ips, minimumTTL, nil
}

func skipDNSName(message []byte, offset int) (int, error) {
	if offset < 0 || offset >= len(message) {
		return 0, io.ErrUnexpectedEOF
	}
	for {
		if offset >= len(message) {
			return 0, io.ErrUnexpectedEOF
		}
		length := int(message[offset])
		if length&0xc0 == 0xc0 {
			if offset+2 > len(message) {
				return 0, io.ErrUnexpectedEOF
			}
			return offset + 2, nil
		}
		if length == 0 {
			return offset + 1, nil
		}
		if length > 63 || offset+1+length > len(message) {
			return 0, errors.New("invalid DNS label")
		}
		offset += 1 + length
	}
}
