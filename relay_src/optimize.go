package main

import (
	"bufio"
	"context"
	"crypto/tls"
	"errors"
	"fmt"
	"net"
	"os"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"
)

// ============================================================
//  hosts 优选引擎（实验性）
//
//  用途：把多个源 hosts 里「同一域名对应的多个 IP」拿来实测，
//  为每个域名挑出访问最快的一条，产出一份新的绑定表交给中继。
//
//  与中继运行时的「DoH + 并发探测」不同，这里是一次性的离线优选：
//  结果写进 relay_pinned_ips.txt，中继按顺序直连，不再实时解析。
//
//  判据分两步，缺一不可：
//    1. 延迟 —— 多次 TCP 握手取中位数（单次测量噪声太大）
//    2. 可用性 —— 完整 TLS 握手 + 发一次 HTTP 请求，确认该节点
//       确实服务这个域名。只看延迟会选中「连得上但不服务该域」
//       的 Fastly 边缘，浏览器会看到 "unknown domain" 错误页。
// ============================================================

type optimizeConfig struct {
	inPath       string
	outPath      string
	port         int
	rounds       int
	timeout      time.Duration
	concurrency  int
	allowPrivate bool
}

// errDomainNotServed 表示该节点明确不服务请求的域名。
var errDomainNotServed = errors.New("node does not serve this domain")

type optimizeJob struct {
	domain string
	ip     net.IP
	order  int
}

type optimizeResult struct {
	ip       net.IP
	order    int
	latency  time.Duration
	verified bool
	err      error
}

// loadCandidateFile 读取「域名 IP」格式的候选表，按域名分组。
// 域名顺序与每个域名下 IP 的顺序都保留首次出现的次序，
// 这样优选失败时退回原顺序的结果是确定的。
func loadCandidateFile(path string) ([]string, map[string][]net.IP, error) {
	file, err := os.Open(path)
	if err != nil {
		return nil, nil, err
	}
	defer file.Close()

	order := []string{}
	byDomain := map[string][]net.IP{}
	seen := map[string]bool{}

	scanner := bufio.NewScanner(file)
	scanner.Buffer(make([]byte, 0, 64*1024), 1024*1024)
	for scanner.Scan() {
		line := scanner.Text()
		if index := strings.IndexByte(line, '#'); index >= 0 {
			line = line[:index]
		}
		fields := strings.Fields(line)
		if len(fields) < 2 {
			continue
		}
		domain, derr := normalizeDomain(fields[0])
		if derr != nil {
			continue
		}
		parsed := net.ParseIP(fields[1])
		if parsed == nil {
			continue
		}
		v4 := parsed.To4()
		if v4 == nil {
			// 本中继只支持 IPv4 上游，IPv6 候选直接丢弃，
			// 否则会占掉名额却永远连不上。
			continue
		}
		key := domain + "|" + v4.String()
		if seen[key] {
			continue
		}
		seen[key] = true
		if _, exists := byDomain[domain]; !exists {
			order = append(order, domain)
		}
		byDomain[domain] = append(byDomain[domain], v4)
	}
	if err := scanner.Err(); err != nil {
		return nil, nil, err
	}
	return order, byDomain, nil
}

// measureTCPConnect 返回一次 TCP 握手耗时。
func measureTCPConnect(ctx context.Context, ip net.IP, port int, timeout time.Duration) (time.Duration, error) {
	address := net.JoinHostPort(ip.String(), strconv.Itoa(port))
	dialer := &net.Dialer{Timeout: timeout}
	start := time.Now()
	conn, err := dialer.DialContext(ctx, "tcp", address)
	if err != nil {
		return 0, err
	}
	elapsed := time.Since(start)
	_ = conn.Close()
	return elapsed, nil
}

func medianDuration(values []time.Duration) time.Duration {
	if len(values) == 0 {
		return 0
	}
	sorted := append([]time.Duration(nil), values...)
	sort.Slice(sorted, func(i, j int) bool { return sorted[i] < sorted[j] })
	return sorted[len(sorted)/2]
}

// verifyServesDomain 确认该节点确实服务这个域名。
//
// 刻意不校验证书链（InsecureSkipVerify）：这里只关心「节点是否认这个
// 域名」，证书是否可信由浏览器自己判断。实测 GitHub 的 Fastly 边缘
// 用一张 CN=*.github.io 的通配证书应答任何 SNI，SAN 里还包含 github.com，
// 所以证书校验也区分不出来 —— 必须走到 HTTP 应用层才能发现
// "unknown domain"。
func verifyServesDomain(ctx context.Context, domain string, ip net.IP, port int, timeout time.Duration) error {
	address := net.JoinHostPort(ip.String(), strconv.Itoa(port))
	dialer := &net.Dialer{Timeout: timeout}
	conn, err := dialer.DialContext(ctx, "tcp", address)
	if err != nil {
		return err
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(timeout))

	tlsConn := tls.Client(conn, &tls.Config{
		ServerName:         domain,
		InsecureSkipVerify: true,
	})
	if err := tlsConn.HandshakeContext(ctx); err != nil {
		return fmt.Errorf("tls handshake: %w", err)
	}

	request := "GET / HTTP/1.1\r\nHost: " + domain +
		"\r\nUser-Agent: Mozilla/5.0 (Linux; Android)\r\nAccept: */*\r\nConnection: close\r\n\r\n"
	if _, err := tlsConn.Write([]byte(request)); err != nil {
		return fmt.Errorf("write request: %w", err)
	}

	buf := make([]byte, 8192)
	n, readErr := tlsConn.Read(buf)
	if n == 0 {
		if readErr != nil {
			return fmt.Errorf("read response: %w", readErr)
		}
		return errors.New("empty response")
	}
	response := string(buf[:n])
	if !strings.HasPrefix(response, "HTTP/") {
		return errors.New("not an HTTP response")
	}

	lower := strings.ToLower(response)
	for _, marker := range []string{"unknown domain", "domain not found", "fastly error"} {
		if strings.Contains(lower, marker) {
			return errDomainNotServed
		}
	}
	return nil
}

// optimizeOne 测一个候选：先量延迟，再验可用性。
// 延迟用多轮中位数；只要有一轮连不上就算该轮失败，
// 全部失败则整体判失败（连不上的节点没有优选价值）。
func optimizeOne(ctx context.Context, job optimizeJob, cfg optimizeConfig) optimizeResult {
	result := optimizeResult{ip: job.ip, order: job.order}

	samples := make([]time.Duration, 0, cfg.rounds)
	for i := 0; i < cfg.rounds; i++ {
		elapsed, err := measureTCPConnect(ctx, job.ip, cfg.port, cfg.timeout)
		if err != nil {
			result.err = err
			return result
		}
		samples = append(samples, elapsed)
	}
	result.latency = medianDuration(samples)

	if err := verifyServesDomain(ctx, job.domain, job.ip, cfg.port, cfg.timeout); err != nil {
		result.err = err
		return result
	}
	result.verified = true
	return result
}

// runOptimize 执行优选并写出结果文件。
//
// 排序规则：验证通过的排前面（按延迟升序），未通过的排后面（保持原顺序）。
// 未通过的候选仍然保留 —— 某域名全部候选都验证失败时，保留它们至少
// 还有连上的机会，直接丢弃会让该域名彻底不可达。
func runOptimize(cfg optimizeConfig) error {
	order, byDomain, err := loadCandidateFile(cfg.inPath)
	if err != nil {
		return err
	}
	if len(order) == 0 {
		return errors.New("candidate file has no usable entries")
	}

	jobs := []optimizeJob{}
	for _, domain := range order {
		for index, ip := range byDomain[domain] {
			if !validUpstreamIP(ip, cfg.allowPrivate) {
				continue
			}
			jobs = append(jobs, optimizeJob{domain: domain, ip: ip, order: index})
		}
	}
	if len(jobs) == 0 {
		return errors.New("no usable public IPv4 candidate")
	}

	results := make([]optimizeResult, len(jobs))
	semaphore := make(chan struct{}, cfg.concurrency)
	var wait sync.WaitGroup
	for index, job := range jobs {
		wait.Add(1)
		go func(index int, job optimizeJob) {
			defer wait.Done()
			semaphore <- struct{}{}
			defer func() { <-semaphore }()
			results[index] = optimizeOne(context.Background(), job, cfg)
		}(index, job)
	}
	wait.Wait()

	grouped := map[string][]optimizeResult{}
	for index, job := range jobs {
		grouped[job.domain] = append(grouped[job.domain], results[index])
	}

	tmp := cfg.outPath + ".tmp"
	file, err := os.Create(tmp)
	if err != nil {
		return err
	}
	writer := bufio.NewWriter(file)

	verifiedDomains := 0
	keptEntries := 0
	fmt.Fprintln(writer, "# 由模块 github_hosts_boost 自动生成，请勿手改")
	fmt.Fprintln(writer, "# hosts 优选模式（实验性）：按实测延迟为每个域名选出最快 IP")
	fmt.Fprintln(writer, "# 格式：域名 IP")
	fmt.Fprintf(writer, "# 生成时间：%s\n", time.Now().UTC().Format("2006-01-02 15:04:05 UTC"))
	fmt.Fprintf(writer, "# 判据：TCP 握手延迟 %d 轮取中位数 + TLS 握手后 HTTP 响应校验\n", cfg.rounds)
	fmt.Fprintln(writer, "# 排序：验证通过的按延迟升序在前，未通过的保持原顺序在后")

	for _, domain := range order {
		entries := grouped[domain]
		if len(entries) == 0 {
			continue
		}
		sort.SliceStable(entries, func(i, j int) bool {
			if entries[i].verified != entries[j].verified {
				return entries[i].verified
			}
			if entries[i].verified {
				return entries[i].latency < entries[j].latency
			}
			return entries[i].order < entries[j].order
		})
		if entries[0].verified {
			verifiedDomains++
		}
		for _, entry := range entries {
			fmt.Fprintf(writer, "%s %s\n", domain, entry.ip.String())
			keptEntries++
		}
	}

	if err := writer.Flush(); err != nil {
		file.Close()
		os.Remove(tmp)
		return err
	}
	if err := file.Close(); err != nil {
		os.Remove(tmp)
		return err
	}
	if err := os.Rename(tmp, cfg.outPath); err != nil {
		os.Remove(tmp)
		return err
	}

	fmt.Printf("optimize done: %d domain(s), %d candidate(s) kept, %d domain(s) with a verified best address\n",
		len(order), keptEntries, verifiedDomains)
	return nil
}
