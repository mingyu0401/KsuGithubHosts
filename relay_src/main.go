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

	maxUpstreamCandidates    = 6
	upstreamFirstByteTimeout = 6 * time.Second
	badIPDuration            = 3 * time.Minute
	goodIPDuration           = 10 * time.Minute

	// 首个 DNS 源返回结果后，等待其余源补充候选 IP 的宽限窗口。
	// 实测 600ms 过短：会漏掉更优 IP，导致中继选到无响应的地址
	// （20.205.243.168 超时，而同域名下 140.82.114.6 正常）。
	// 1.5s 能在候选完整性与首屏延迟之间取得平衡。
	resolveGraceWindow = 1500 * time.Millisecond
)

type resolveFunc func(context.Context, string) ([]net.IP, error)

type Relay struct {
	resolve      resolveFunc
	verbose      bool
	allowPrivate bool
	allowed      *DomainAllowlist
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

func main() {
	httpAddr := flag.String("http", "127.0.0.1:80", "HTTP listen address")
	httpsAddr := flag.String("https", "127.0.0.1:443", "HTTPS listen address")
	verbose := flag.Bool("verbose", false, "log individual connections")
	allowFile := flag.String("allowlist", "", "file with allowed domains, one per line; "+
		"supports exact names and *.suffix wildcards; empty or missing file allows all")
	flag.Parse()

	log.SetFlags(log.Ldate | log.Ltime | log.LUTC)
	resolver := NewResolver()
	relay := &Relay{resolve: resolver.Resolve, verbose: *verbose}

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

	listeners := make([]net.Listener, 0, len(configs))
	errCh := make(chan error, len(configs))
	for _, config := range configs {
		listener, err := net.Listen("tcp", config.addr)
		if err != nil {
			for _, opened := range listeners {
				_ = opened.Close()
			}
			log.Fatalf("listen %s: %v", config.addr, err)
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
	}
	if err != nil {
		r.logf("request rejected: %v", err)
		return
	}

	// Reject anything outside the allowlist before resolving or dialling.
	// Without this the relay would forward any hostname an app asks for,
	// which makes it a general-purpose proxy on the device.
	if !r.allowed.Allows(domain) {
		r.logf("blocked %s: not in allowlist", domain)
		return
	}

	ctx, cancel := context.WithTimeout(context.Background(), 20*time.Second)
	defer cancel()
	ips, err := r.resolve(ctx, domain)
	if err != nil {
		r.logf("resolve %s: %v", domain, err)
		return
	}
	upstream, err := dialUpstream(ctx, ips, port, initial, r.allowPrivate)
	if err != nil {
		r.logf("connect %s: %v", domain, err)
		return
	}
	defer upstream.Close()

	_ = client.SetDeadline(time.Time{})
	_ = upstream.SetDeadline(time.Time{})
	r.logf("relay %s via %s", domain, upstream.RemoteAddr())
	relayStreams(reader, client, upstream)
}

func (r *Relay) logf(format string, args ...any) {
	if r.verbose {
		log.Printf(format, args...)
	}
}

func relayStreams(clientReader *bufio.Reader, client, upstream net.Conn) {
	done := make(chan struct{}, 1)
	go func() {
		_, _ = io.Copy(upstream, clientReader)
		closeWrite(upstream)
		closeRead(client)
		done <- struct{}{}
	}()
	_, _ = io.Copy(client, upstream)
	closeWrite(client)
	closeRead(upstream)
	<-done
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
	return dialUpstream(ctx, ips, port, nil, allowPrivate)
}

// dialUpstream races several candidate addresses and only accepts a connection
// that answers with at least one byte. Some GitHub edge addresses complete the
// TCP handshake and then never reply, which a plain dial would treat as success.
func dialUpstream(ctx context.Context, ips []net.IP, port int, initial []byte, allowPrivate bool) (net.Conn, error) {
	candidates := []net.IP{}
	for _, ip := range ips {
		if validUpstreamIP(ip, allowPrivate) && !isBlacklisted(ip) {
			candidates = append(candidates, ip)
		}
	}
	if len(candidates) == 0 {
		for _, ip := range ips {
			if validUpstreamIP(ip, allowPrivate) {
				candidates = append(candidates, ip)
			}
		}
	}
	if len(candidates) == 0 {
		return nil, errors.New("no usable public IPv4 address")
	}
	sort.SliceStable(candidates, func(i, j int) bool {
		return isKnownGood(candidates[i]) && !isKnownGood(candidates[j])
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
				markGood(result.ip)
				return result.conn, nil
			}
			blacklist(result.ip)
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
	_ = conn.SetDeadline(time.Now().Add(upstreamFirstByteTimeout))
	if _, err = conn.Write(initial); err != nil {
		conn.Close()
		return nil, err
	}
	head := make([]byte, 1)
	if _, err = io.ReadFull(conn, head); err != nil {
		conn.Close()
		return nil, fmt.Errorf("no response within %s", upstreamFirstByteTimeout)
	}
	_ = conn.SetDeadline(time.Time{})
	return &prefixedConn{Conn: conn, pending: head}, nil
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

var (
	blacklistMu sync.Mutex
	badIPs      = map[string]time.Time{}
	goodIPs     = map[string]time.Time{}
)

func blacklist(ip net.IP) {
	blacklistMu.Lock()
	defer blacklistMu.Unlock()
	badIPs[ip.String()] = time.Now().Add(badIPDuration)
	delete(goodIPs, ip.String())
}

func markGood(ip net.IP) {
	blacklistMu.Lock()
	defer blacklistMu.Unlock()
	goodIPs[ip.String()] = time.Now().Add(goodIPDuration)
	delete(badIPs, ip.String())
}

func isBlacklisted(ip net.IP) bool {
	blacklistMu.Lock()
	defer blacklistMu.Unlock()
	key := ip.String()
	if expires, ok := badIPs[key]; ok {
		if time.Now().Before(expires) {
			return true
		}
		delete(badIPs, key)
	}
	return false
}

func isKnownGood(ip net.IP) bool {
	blacklistMu.Lock()
	defer blacklistMu.Unlock()
	key := ip.String()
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
