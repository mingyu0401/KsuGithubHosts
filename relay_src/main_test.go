package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"encoding/binary"
	"errors"
	"fmt"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"os"
	"path/filepath"
	"strconv"
	"strings"
	"testing"
	"time"
)

// buildClientHello returns a minimal TLS record carrying an SNI hostname,
// matching the layout readClientHello expects.
func buildClientHello(t *testing.T, name string) []byte {
	t.Helper()
	extension := make([]byte, 5+len(name))
	binary.BigEndian.PutUint16(extension[0:2], uint16(3+len(name)))
	extension[2] = 0
	binary.BigEndian.PutUint16(extension[3:5], uint16(len(name)))
	copy(extension[5:], name)

	body := []byte{3, 3}
	body = append(body, make([]byte, 32)...)
	body = append(body, 0)                // session ID
	body = append(body, 0, 2, 0x13, 0x01) // cipher suites
	body = append(body, 1, 0)             // compression methods
	extensions := make([]byte, 4)
	binary.BigEndian.PutUint16(extensions[2:4], uint16(len(extension)))
	extensions = append(extensions, extension...)
	body = append(body, byte(len(extensions)>>8), byte(len(extensions)))
	body = append(body, extensions...)

	handshake := []byte{1, byte(len(body) >> 16), byte(len(body) >> 8), byte(len(body))}
	handshake = append(handshake, body...)
	record := []byte{22, 3, 1, byte(len(handshake) >> 8), byte(len(handshake))}
	return append(record, handshake...)
}

func TestNormalizeDomain(t *testing.T) {
	valid := map[string]string{
		"Example.COM.":              "example.com",
		"raw.githubusercontent.com": "raw.githubusercontent.com",
		"a-b.example":               "a-b.example",
	}
	for input, expected := range valid {
		actual, err := normalizeDomain(input)
		if err != nil || actual != expected {
			t.Fatalf("normalizeDomain(%q) = %q, %v; want %q", input, actual, err, expected)
		}
	}
	invalid := []string{"", "127.0.0.1", "*.github.io", "-bad.example", "bad-.example", "bad_domain.example", "a..b"}
	for _, input := range invalid {
		if _, err := normalizeDomain(input); err == nil {
			t.Fatalf("normalizeDomain(%q) unexpectedly succeeded", input)
		}
	}
}

func TestReadHTTPHost(t *testing.T) {
	input := "GET / HTTP/1.1\r\nUser-Agent: test\r\nHost: Example.COM:80\r\n\r\n"
	domain, raw, err := readHTTPHost(bufio.NewReader(strings.NewReader(input)))
	if err != nil {
		t.Fatal(err)
	}
	if domain != "example.com" || string(raw) != input {
		t.Fatalf("unexpected result: domain=%q raw=%q", domain, raw)
	}
}

func TestReadClientHello(t *testing.T) {
	name := "example.com"
	extension := make([]byte, 5+len(name))
	binary.BigEndian.PutUint16(extension[0:2], uint16(3+len(name)))
	extension[2] = 0
	binary.BigEndian.PutUint16(extension[3:5], uint16(len(name)))
	copy(extension[5:], name)

	body := []byte{3, 3}
	body = append(body, make([]byte, 32)...)
	body = append(body, 0)                // session ID
	body = append(body, 0, 2, 0x13, 0x01) // cipher suites
	body = append(body, 1, 0)             // compression methods
	extensions := make([]byte, 4)
	binary.BigEndian.PutUint16(extensions[2:4], uint16(len(extension)))
	extensions = append(extensions, extension...)
	body = append(body, byte(len(extensions)>>8), byte(len(extensions)))
	body = append(body, extensions...)

	handshake := []byte{1, byte(len(body) >> 16), byte(len(body) >> 8), byte(len(body))}
	handshake = append(handshake, body...)
	record := []byte{22, 3, 1, byte(len(handshake) >> 8), byte(len(handshake))}
	record = append(record, handshake...)

	domain, raw, err := readClientHello(bufio.NewReader(bytes.NewReader(record)))
	if err != nil {
		t.Fatal(err)
	}
	if domain != name || !bytes.Equal(raw, record) {
		t.Fatalf("unexpected result: domain=%q", domain)
	}
}

func TestDNSMessageRoundTrip(t *testing.T) {
	query, err := buildDNSQuery(0x1234, "example.com")
	if err != nil {
		t.Fatal(err)
	}
	response := append([]byte(nil), query...)
	binary.BigEndian.PutUint16(response[2:4], 0x8180)
	binary.BigEndian.PutUint16(response[6:8], 1)
	response = append(response,
		0xc0, 0x0c, // compressed owner name
		0, 1, // A
		0, 1, // IN
		0, 0, 0, 60, // TTL
		0, 4, // IPv4 length
		93, 184, 216, 34,
	)
	ips, ttl, err := parseDNSResponse(0x1234, response)
	if err != nil {
		t.Fatal(err)
	}
	if ttl != 60 || len(ips) != 1 || !ips[0].Equal(net.ParseIP("93.184.216.34")) {
		t.Fatalf("unexpected DNS response: ips=%v ttl=%d", ips, ttl)
	}
}

func TestUDPResolver(t *testing.T) {
	server, err := net.ListenPacket("udp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer server.Close()
	serverDone := make(chan error, 1)
	go func() {
		query := make([]byte, 512)
		count, client, readErr := server.ReadFrom(query)
		if readErr != nil {
			serverDone <- readErr
			return
		}
		response := append([]byte(nil), query[:count]...)
		binary.BigEndian.PutUint16(response[2:4], 0x8180)
		binary.BigEndian.PutUint16(response[6:8], 1)
		response = append(response,
			0xc0, 0x0c, 0, 1, 0, 1,
			0, 0, 0, 45, 0, 4,
			93, 184, 216, 34,
		)
		_, writeErr := server.WriteTo(response, client)
		serverDone <- writeErr
	}()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	ips, ttl, err := queryUDP(ctx, server.LocalAddr().String(), "example.com")
	if err != nil {
		t.Fatal(err)
	}
	if err := <-serverDone; err != nil {
		t.Fatal(err)
	}
	if ttl != 45 || len(ips) != 1 || !ips[0].Equal(net.ParseIP("93.184.216.34")) {
		t.Fatalf("unexpected UDP result: ips=%v ttl=%d", ips, ttl)
	}
}

func TestLiveDoH(t *testing.T) {
	if os.Getenv("ACCESS_ACCELERATOR_ONLINE_TEST") == "" {
		t.Skip("online test disabled")
	}
	ctx, cancel := context.WithTimeout(context.Background(), 12*time.Second)
	defer cancel()
	ips, err := NewResolver().Resolve(ctx, "steamcommunity.com")
	if err != nil {
		t.Fatal(err)
	}
	for _, ip := range ips {
		if !validUpstreamIP(ip, false) {
			t.Fatalf("resolver returned unusable address %v", ip)
		}
	}
	t.Logf("resolved addresses: %v", ips)
}

func TestTLSRelayPreservesEndToEndTLS(t *testing.T) {
	upstream := httptest.NewTLSServer(http.HandlerFunc(func(writer http.ResponseWriter, request *http.Request) {
		_, _ = io.WriteString(writer, "relay-ok")
	}))
	defer upstream.Close()

	parsedURL, err := url.Parse(upstream.URL)
	if err != nil {
		t.Fatal(err)
	}
	port, err := strconv.Atoi(parsedURL.Port())
	if err != nil {
		t.Fatal(err)
	}

	resolve := func(context.Context, string) ([]net.IP, error) {
		return []net.IP{net.ParseIP("127.0.0.1")}, nil
	}
	relay := &Relay{resolve: resolve, allowPrivate: true, verbose: true}
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	go func() {
		conn, acceptErr := listener.Accept()
		if acceptErr == nil {
			relay.handle(conn, port, true)
		}
	}()

	tlsConfig := &tls.Config{ServerName: "example.com", InsecureSkipVerify: true} // test certificate only
	client, err := tls.Dial("tcp", listener.Addr().String(), tlsConfig)
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	_ = client.SetDeadline(time.Now().Add(5 * time.Second))
	_, _ = fmt.Fprintf(client, "GET / HTTP/1.1\r\nHost: example.com\r\nConnection: close\r\n\r\n")
	response, err := http.ReadResponse(bufio.NewReader(client), &http.Request{Method: http.MethodGet})
	if err != nil {
		t.Fatal(err)
	}
	defer response.Body.Close()
	body, err := io.ReadAll(response.Body)
	if err != nil {
		t.Fatal(err)
	}
	if string(body) != "relay-ok" {
		t.Fatalf("unexpected upstream response %q", body)
	}
}

func TestDomainAllowlistExact(t *testing.T) {
	list := NewDomainAllowlist([]string{"github.com", "api.github.com"})

	for _, domain := range []string{"github.com", "api.github.com", "GITHUB.COM", "github.com."} {
		if !list.Allows(domain) {
			t.Errorf("expected %q to be allowed", domain)
		}
	}
	for _, domain := range []string{"example.com", "evil.com", "github.com.evil.com", "notgithub.com"} {
		if list.Allows(domain) {
			t.Errorf("expected %q to be blocked", domain)
		}
	}
}

func TestDomainAllowlistWildcard(t *testing.T) {
	list := NewDomainAllowlist([]string{"*.githubusercontent.com"})

	for _, domain := range []string{
		"raw.githubusercontent.com",
		"avatars.githubusercontent.com",
		"githubusercontent.com", // bare apex
	} {
		if !list.Allows(domain) {
			t.Errorf("expected %q to be allowed", domain)
		}
	}
	for _, domain := range []string{
		"example.com",
		"evilgithubusercontent.com",
		"githubusercontent.com.evil.com",
	} {
		if list.Allows(domain) {
			t.Errorf("expected %q to be blocked", domain)
		}
	}
}

func TestDomainAllowlistEmptyAllowsAll(t *testing.T) {
	// nil and empty lists must preserve the previous open-proxy behaviour.
	var nilList *DomainAllowlist
	if !nilList.Allows("anything.example") {
		t.Error("nil allowlist should allow everything")
	}
	if !NewDomainAllowlist(nil).Allows("anything.example") {
		t.Error("empty allowlist should allow everything")
	}
	if !NewDomainAllowlist([]string{"# only a comment", "  "}).Allows("anything.example") {
		t.Error("comment-only allowlist should allow everything")
	}
	if !NewDomainAllowlist([]string{"*"}).Allows("anything.example") {
		t.Error("wildcard-star allowlist should allow everything")
	}
}

func TestLoadAllowlistFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "allow.txt")
	content := "# comment line\n\ngithub.com\n*.githubusercontent.com   # inline comment\n  api.github.com  \n"
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}

	list, err := loadAllowlistFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if list.Empty() {
		t.Fatal("expected a populated allowlist")
	}
	for _, domain := range []string{"github.com", "api.github.com", "raw.githubusercontent.com"} {
		if !list.Allows(domain) {
			t.Errorf("expected %q to be allowed", domain)
		}
	}
	if list.Allows("example.com") {
		t.Error("expected example.com to be blocked")
	}
}

func TestRelayBlocksDomainOutsideAllowlist(t *testing.T) {
	// The relay must refuse before it resolves or dials anything.
	resolved := false
	relay := &Relay{
		resolve: func(context.Context, string) ([]net.IP, error) {
			resolved = true
			return []net.IP{net.ParseIP("127.0.0.1")}, nil
		},
		allowed: NewDomainAllowlist([]string{"github.com"}),
	}

	client, server := net.Pipe()
	defer client.Close()
	go relay.handle(server, 443, true)

	hello := buildClientHello(t, "evil.example")
	_ = client.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := client.Write(hello); err != nil {
		t.Fatal(err)
	}

	// Expect the connection to be closed without any upstream activity.
	buf := make([]byte, 1)
	if _, err := client.Read(buf); err == nil {
		t.Fatal("expected the relay to close the connection")
	}
	if resolved {
		t.Fatal("relay resolved a blocked domain; it must reject before resolving")
	}
}

// TestRelayRejectsBlockedDomainWithTCPReset 验证被拒绝的域名在真实 TCP 套接字上
// 收到的是 RST（ECONNRESET）而不是正常关闭（EOF）：去广告模块把域名指到 0.0.0.0 时，
// 客户端连到本地回环被中继接走，只有立即 RST 才能让它马上回退系统 DNS 而不是等超时。
func TestRelayRejectsBlockedDomainWithTCPReset(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	relay := &Relay{
		resolve: func(context.Context, string) ([]net.IP, error) {
			t.Error("blocked domain must not be resolved")
			return nil, nil
		},
		allowed: NewDomainAllowlist([]string{"github.com"}),
	}

	done := make(chan struct{})
	go func() {
		defer close(done)
		conn, aerr := ln.Accept()
		if aerr != nil {
			return
		}
		relay.handle(conn, 443, true)
	}()

	client, err := net.DialTimeout("tcp", ln.Addr().String(), 2*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	_ = client.SetDeadline(time.Now().Add(2 * time.Second))
	if _, err := client.Write(buildClientHello(t, "httpdns.bilivideo.com")); err != nil {
		t.Fatal(err)
	}

	buf := make([]byte, 16)
	_, rerr := client.Read(buf)
	if rerr == nil || errors.Is(rerr, io.EOF) {
		t.Fatalf("expected TCP reset (ECONNRESET) for blocked domain, got %v", rerr)
	}
	<-done
}

// TestProbeUpstreamRejectsTLSAlert 验证核心修复：节点回 TLS alert 时必须判失败。
// 实测踩坑：只读 1 个字节就判成功，会让 api.github.com 的节点被当成
// github.com 的可用节点，浏览器拿到 "Whoa there! invalid request"。
func TestProbeUpstreamRejectsTLSAlert(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		buf := make([]byte, 4096)
		_, _ = conn.Read(buf)
		// TLS alert: ContentType 0x15
		_, _ = conn.Write([]byte{0x15, 0x03, 0x03, 0x00, 0x02, 0x02, 0x28})
	}()

	addr := ln.Addr().(*net.TCPAddr)
	conn, err := probeUpstream(context.Background(), addr.IP, addr.Port, []byte("hello"))
	if err == nil {
		conn.Close()
		t.Fatal("expected probeUpstream to reject a TLS alert response")
	}
	if !errors.Is(err, errTLSAlert) {
		t.Fatalf("expected errTLSAlert, got %v", err)
	}
}

// TestProbeUpstreamAcceptsHandshake 验证完整的服务端握手 flight 会被接受，
// 且探测时读掉的字节会原样回放给客户端。
func TestProbeUpstreamAcceptsHandshake(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	flight := append(fakeServerFlight(), tlsRecord(0x17, []byte("payload"))...)
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		buf := make([]byte, 4096)
		_, _ = conn.Read(buf)
		_, _ = conn.Write(flight)
	}()

	addr := ln.Addr().(*net.TCPAddr)
	conn, err := probeUpstream(context.Background(), addr.IP, addr.Port, []byte("hello"))
	if err != nil {
		t.Fatalf("expected handshake to be accepted, got %v", err)
	}
	defer conn.Close()

	// 探测读掉的完整记录必须回放（包括 flight 之后仍在 socket 里的数据）。
	got := make([]byte, len(flight))
	if _, err := io.ReadFull(conn, got); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, flight) {
		t.Fatalf("probe consumed bytes were not replayed: got %x want %x", got, flight)
	}
}

// TestProbeUpstreamRejectsStalledFlight 验证核心修复：只回 ServerHello
// 就掐断后续 flight 的节点必须判失败（这正是「日志显示已转发、浏览器却转圈」的根因）。
func TestProbeUpstreamRejectsStalledFlight(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		buf := make([]byte, 4096)
		_, _ = conn.Read(buf)
		// 只写 ServerHello 记录，后面的握手 flight 永远不来
		hello := fakeTLS13ServerHello(false)
		_, _ = conn.Write(hello)
		time.Sleep(3 * time.Second)
	}()

	addr := ln.Addr().(*net.TCPAddr)
	start := time.Now()
	conn, err := probeUpstream(context.Background(), addr.IP, addr.Port, []byte("hello"))
	if err == nil {
		conn.Close()
		t.Fatal("expected a ServerHello-only upstream to be rejected")
	}
	if time.Since(start) > 3*time.Second {
		t.Fatalf("probe took too long to reject a stalled flight: %s", time.Since(start))
	}
}

// TestProbeUpstreamRejectsPartialEncryptedFlight 验证 TLS 1.3 握手只收到
// 第一个加密记录（~570 字节）就被掐断时仍判失败，不会被当成完整 flight。
func TestProbeUpstreamRejectsPartialEncryptedFlight(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		buf := make([]byte, 4096)
		_, _ = conn.Read(buf)
		_, _ = conn.Write(fakeTLS13ServerHello(false))
		_, _ = conn.Write(tlsRecord(0x14, []byte{0x01}))
		_, _ = conn.Write(tlsRecord(0x17, make([]byte, 570)))
		time.Sleep(3 * time.Second)
	}()

	addr := ln.Addr().(*net.TCPAddr)
	conn, err := probeUpstream(context.Background(), addr.IP, addr.Port, []byte("hello"))
	if err == nil {
		conn.Close()
		t.Fatal("expected a partial TLS 1.3 flight to be rejected")
	}
}

// TestProbeUpstreamAcceptsFullTLS13Flight 验证完整 TLS 1.3 flight
// （ServerHello + CCS + 足够大的加密记录）被接受并原样回放。
func TestProbeUpstreamAcceptsFullTLS13Flight(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	flight := append(fakeTLS13ServerHello(false), tlsRecord(0x14, []byte{0x01})...)
	flight = append(flight, tlsRecord(0x17, make([]byte, probeMinFlightBytes))...)
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		buf := make([]byte, 4096)
		_, _ = conn.Read(buf)
		_, _ = conn.Write(flight)
	}()

	addr := ln.Addr().(*net.TCPAddr)
	conn, err := probeUpstream(context.Background(), addr.IP, addr.Port, []byte("hello"))
	if err != nil {
		t.Fatalf("expected full TLS 1.3 flight to be accepted, got %v", err)
	}
	defer conn.Close()
	got := make([]byte, len(flight))
	if _, err := io.ReadFull(conn, got); err != nil {
		t.Fatal(err)
	}
	if !bytes.Equal(got, flight) {
		t.Fatal("TLS 1.3 flight bytes were not replayed intact")
	}
}

// TestProbeUpstreamAcceptsResumedTLS13Flight 验证会话恢复的小 flight
// （ServerHello 带 pre_shared_key + CCS + 少量加密记录）被接受。
func TestProbeUpstreamAcceptsResumedTLS13Flight(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	flight := append(fakeTLS13ServerHello(true), tlsRecord(0x14, []byte{0x01})...)
	flight = append(flight, tlsRecord(0x17, make([]byte, 120))...)
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		buf := make([]byte, 4096)
		_, _ = conn.Read(buf)
		_, _ = conn.Write(flight)
	}()

	addr := ln.Addr().(*net.TCPAddr)
	conn, err := probeUpstream(context.Background(), addr.IP, addr.Port, []byte("hello"))
	if err != nil {
		t.Fatalf("expected resumed TLS 1.3 flight to be accepted, got %v", err)
	}
	defer conn.Close()
}

// TestParseServerHello 验证 ServerHello 解析：TLS 1.3 识别、会话恢复识别。
func TestParseServerHello(t *testing.T) {
	bodyOf := func(rec []byte) []byte { return rec[tlsRecordHeaderLen:] }
	if tls13, resumed := parseServerHello(bodyOf(fakeTLS13ServerHello(false))); !tls13 || resumed {
		t.Fatalf("expected tls13=true resumed=false, got %v %v", tls13, resumed)
	}
	if tls13, resumed := parseServerHello(bodyOf(fakeTLS13ServerHello(true))); !tls13 || !resumed {
		t.Fatalf("expected tls13=true resumed=true, got %v %v", tls13, resumed)
	}
	if tls13, resumed := parseServerHello(bodyOf(tlsRecord(0x16, fakeServerFlight()[tlsRecordHeaderLen:]))); tls13 || resumed {
		t.Fatalf("expected TLS 1.2 hello to parse as tls13=false, got %v %v", tls13, resumed)
	}
}

func TestProbeUpstreamRejectsTruncatedHandshake(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		_, _ = io.ReadFull(conn, make([]byte, len("hello")))
		_, _ = conn.Write([]byte{0x16, 0x03, 0x03, 0x00, 0x07, 0x02})
	}()

	addr := ln.Addr().(*net.TCPAddr)
	conn, err := probeUpstream(context.Background(), addr.IP, addr.Port, []byte("hello"))
	if err == nil {
		conn.Close()
		t.Fatal("accepted a TLS handshake record cut short")
	}
	if !errors.Is(err, io.ErrUnexpectedEOF) {
		t.Fatalf("expected truncated record error, got %v", err)
	}
}

// TestUpstreamIP 验证从连接地址解析出 IP。
func TestUpstreamIP(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		conn, err := ln.Accept()
		if err == nil {
			conn.Close()
		}
	}()
	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	ip := upstreamIP(conn)
	if ip == nil || ip.String() != "127.0.0.1" {
		t.Fatalf("expected 127.0.0.1, got %v", ip)
	}
}

// TestPrefixedConnReplaysPending 验证探测阶段读掉的字节会先于底层数据返回。
//
// 注意：这里刻意不用 io.Copy 断言 —— 实测验证过，prefixedConn 嵌入的是
// net.Conn 接口（不含 WriteTo），io.Copy 本来就走 Read 路径，
// 用 io.Copy 写断言属于假阳性测试，禁用 WriteTo 后依然通过。
// 真正要守住的是 Read 的回放顺序。
func TestPrefixedConnReplaysPending(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	body := []byte("BODY-AFTER-HEADER")
	go func() {
		conn, err := ln.Accept()
		if err != nil {
			return
		}
		defer conn.Close()
		_, _ = conn.Write(body)
		time.Sleep(300 * time.Millisecond)
	}()

	conn, err := net.Dial("tcp", ln.Addr().String())
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()

	pending := []byte{0x16, 0x03, 0x03, 0x00, 0x2a}
	pc := &prefixedConn{Conn: conn, pending: pending}

	// 第一批 Read 必须只返回 pending，且不消耗底层数据
	first := make([]byte, 16)
	n, err := pc.Read(first)
	if err != nil {
		t.Fatalf("first Read failed: %v", err)
	}
	if !bytes.Equal(first[:n], pending) {
		t.Fatalf("pending not replayed first: got %x want %x", first[:n], pending)
	}

	// 之后才轮到底层数据
	rest := make([]byte, len(body))
	if _, err := io.ReadFull(pc, rest); err != nil {
		t.Fatalf("reading underlying data failed: %v", err)
	}
	if !bytes.Equal(rest, body) {
		t.Fatalf("underlying data mismatch: got %x want %x", rest, body)
	}
}

// TestGoodIPsArePerDomain 验证好/坏节点记录按域名隔离：
// avatars 的好节点不得让 github.com 优先采用它（它不服务 github.com，
// 会导致 Fastly "unknown domain"）。
func TestGoodIPsArePerDomain(t *testing.T) {
	ip := net.ParseIP("185.199.111.133")
	if ip == nil {
		t.Fatal("bad test IP")
	}

	blacklistMu.Lock()
	badIPs = map[string]time.Time{}
	goodIPs = map[string]time.Time{}
	blacklistMu.Unlock()

	markGood("avatars.githubusercontent.com", ip)

	if !isKnownGood("avatars.githubusercontent.com", ip) {
		t.Fatal("expected the IP to be good for its own domain")
	}
	if isKnownGood("github.com", ip) {
		t.Fatal("good IP leaked across domains: github.com must not treat it as good")
	}
	if isBlacklisted("github.com", ip) {
		t.Fatal("unexpected blacklist state for github.com")
	}

	blacklist("github.com", ip)
	if !isBlacklisted("github.com", ip) {
		t.Fatal("expected blacklist for github.com")
	}
	if isBlacklisted("avatars.githubusercontent.com", ip) {
		t.Fatal("blacklist leaked across domains")
	}

	blacklistMu.Lock()
	badIPs = map[string]time.Time{}
	goodIPs = map[string]time.Time{}
	blacklistMu.Unlock()
}

// TestSeedIPsLookup 验证静态候选池的解析与查表。
func TestSeedIPsLookup(t *testing.T) {
	seeds := NewSeedIPs()
	seeds.Add("github.com", "20.205.243.166")
	seeds.Add("github.com", "140.82.112.25")
	// 重复 IP 应被去重
	seeds.Add("github.com", "20.205.243.166")
	// 非法条目必须忽略，不能污染候选池
	seeds.Add("github.com", "not-an-ip")
	seeds.Add("", "1.2.3.4")
	seeds.Add("api.github.com", "20.205.243.168")

	got := seeds.Lookup("github.com")
	if len(got) != 2 {
		t.Fatalf("expected 2 deduped seeds for github.com, got %d (%v)", len(got), got)
	}
	if got[0].String() != "20.205.243.166" || got[1].String() != "140.82.112.25" {
		t.Fatalf("unexpected seed order/content: %v", got)
	}

	if len(seeds.Lookup("api.github.com")) != 1 {
		t.Fatal("expected one seed for api.github.com")
	}
	if seeds.Lookup("unknown.example.com") != nil {
		t.Fatal("expected nil for a domain without seeds")
	}
	// 大小写与末尾点必须归一化
	if len(seeds.Lookup("GitHub.COM.")) != 2 {
		t.Fatal("lookup must be case- and trailing-dot-insensitive")
	}
	if seeds.Len() != 2 {
		t.Fatalf("expected 2 domains with seeds, got %d", seeds.Len())
	}
}

// TestLoadSeedFile 验证文件加载：注释、空行、内联注释、格式错误都要处理好。
func TestLoadSeedFile(t *testing.T) {
	content := `# 由模块生成
# 格式：域名 IP
github.com 20.205.243.166
github.com 20.205.243.166   # 重复项

api.github.com 20.205.243.168
badline-without-ip
raw.githubusercontent.com 185.199.110.133
`
	path := filepath.Join(t.TempDir(), "seeds.txt")
	if err := os.WriteFile(path, []byte(content), 0o644); err != nil {
		t.Fatal(err)
	}

	seeds, err := loadSeedFile(path)
	if err != nil {
		t.Fatalf("loadSeedFile failed: %v", err)
	}
	if len(seeds.Lookup("github.com")) != 1 {
		t.Fatal("duplicate and inline comment handling is wrong for github.com")
	}
	if len(seeds.Lookup("api.github.com")) != 1 {
		t.Fatal("api.github.com seed missing")
	}
	if len(seeds.Lookup("raw.githubusercontent.com")) != 1 {
		t.Fatal("raw.githubusercontent.com seed missing")
	}
	if seeds.Len() != 3 {
		t.Fatalf("expected 3 domains, got %d", seeds.Len())
	}
}

// TestSeedFallbackWhenResolveFails 验证核心行为：DoH/UDP 全部失败时，
// 中继必须用静态池兜底，而不是让请求挂死。
func TestSeedFallbackWhenResolveFails(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	// 假上游：收到任何数据都回一个合法的 TLS Handshake record
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				buf := make([]byte, 4096)
				_, _ = c.Read(buf)
				_, _ = c.Write(fakeServerFlight())
				time.Sleep(200 * time.Millisecond)
			}(conn)
		}
	}()

	addr := ln.Addr().(*net.TCPAddr)
	seeds := NewSeedIPs()
	seeds.Add("github.com", addr.IP.String())

	relay := &Relay{
		resolve: func(context.Context, string) ([]net.IP, error) {
			return nil, errors.New("all DoH and UDP servers timed out")
		},
		verbose:      true,
		allowed:      NewDomainAllowlist([]string{"github.com"}),
		seeds:        seeds,
		allowPrivate: true,
	}

	client, server := net.Pipe()
	go relay.handle(server, addr.Port, true)

	hello := buildTestClientHello(t, "github.com")
	if _, err := client.Write(hello); err != nil {
		t.Fatal(err)
	}
	_ = client.SetReadDeadline(time.Now().Add(5 * time.Second))
	head := make([]byte, 5)
	if _, err := io.ReadFull(client, head); err != nil {
		t.Fatalf("relay did not fall back to the static seed: %v", err)
	}
	if head[0] != 0x16 {
		t.Fatalf("expected a TLS handshake record from the seeded upstream, got %x", head[0])
	}
	client.Close()
}

// buildTestClientHello 构造一个带 SNI 的最小 TLS ClientHello。
func buildTestClientHello(t *testing.T, serverName string) []byte {
	t.Helper()
	sni := []byte(serverName)
	// ServerNameList: type(1) + length(2) + name_type(1) + name_len(2) + name
	sniEntry := append([]byte{0x00, byte(len(sni) >> 8), byte(len(sni))}, sni...)
	sniList := append([]byte{byte(len(sniEntry) >> 8), byte(len(sniEntry))}, sniEntry...)
	sniExt := append([]byte{0x00, 0x00, byte(len(sniList) >> 8), byte(len(sniList))}, sniList...)

	extensions := sniExt
	body := []byte{0x03, 0x03}                  // legacy_version
	body = append(body, make([]byte, 32)...)    // random
	body = append(body, 0x00)                   // session_id length
	body = append(body, 0x00, 0x02, 0x00, 0x2f) // cipher suites
	body = append(body, 0x01, 0x00)             // compression methods
	body = append(body, byte(len(extensions)>>8), byte(len(extensions)))
	body = append(body, extensions...)

	handshake := append([]byte{0x01, byte(len(body) >> 16), byte(len(body) >> 8), byte(len(body))}, body...)
	record := append([]byte{0x16, 0x03, 0x01, byte(len(handshake) >> 8), byte(len(handshake))}, handshake...)
	return record
}

// tlsRecord 包装一条 TLS record（5 字节头 + payload）。
func tlsRecord(contentType byte, payload []byte) []byte {
	rec := []byte{contentType, 0x03, 0x03, byte(len(payload) >> 8), byte(len(payload))}
	return append(rec, payload...)
}

// fakeServerFlight 构造 TLS 1.2 风格的完整服务端 flight：
// ServerHello（无扩展，tls13=false）+ ServerHelloDone。
// probeUpstream 读到 ServerHelloDone 即认定握手完整并放行。
func fakeServerFlight() []byte {
	body := []byte{0x03, 0x03}
	body = append(body, make([]byte, 32)...)
	body = append(body, 0x00)                         // session_id len
	body = append(body, 0x13, 0x01, 0x00, 0x00, 0x00) // cipher + compression + ext len
	hello := append([]byte{0x02, byte(len(body) >> 16), byte(len(body) >> 8), byte(len(body))}, body...)
	done := []byte{14, 0x00, 0x00, 0x00}
	return append(tlsRecord(0x16, hello), tlsRecord(0x16, done)...)
}

// fakeTLS13ServerHello 构造带 supported_versions=0x0304 扩展的 TLS 1.3 ServerHello；
// psk=true 时附带 pre_shared_key 扩展（会话恢复）。
func fakeTLS13ServerHello(psk bool) []byte {
	body := []byte{0x03, 0x03}
	body = append(body, make([]byte, 32)...)
	body = append(body, 0x00)             // session_id len
	body = append(body, 0x13, 0x01, 0x00) // cipher + compression
	exts := []byte{0x00, 0x2b, 0x00, 0x02, 0x03, 0x04} // supported_versions
	if psk {
		exts = append(exts, 0x00, 0x29, 0x00, 0x02, 0x00, 0x00) // pre_shared_key
	}
	body = append(body, byte(len(exts)>>8), byte(len(exts)))
	body = append(body, exts...)
	hello := append([]byte{0x02, byte(len(body) >> 16), byte(len(body) >> 8), byte(len(body))}, body...)
	return tlsRecord(0x16, hello)
}

// TestInvalidateCache 验证 DNS 缓存能被主动作废。
func TestInvalidateCache(t *testing.T) {
	r := NewResolver()
	ips := []net.IP{net.ParseIP("20.205.243.166")}
	r.cacheSuccess("github.com", ips, 300)

	if _, ok := r.cache["github.com"]; !ok {
		t.Fatal("expected the entry to be cached")
	}
	r.Invalidate("github.com")
	if _, ok := r.cache["github.com"]; ok {
		t.Fatal("expected Invalidate to drop the cached entry")
	}
	// 重复作废不应 panic
	r.Invalidate("github.com")
	r.Invalidate("never-cached.example.com")
}

// TestRelayRetriesAfterCandidatesFail 验证核心修复：候选全部连不上时，
// 中继必须作废 DNS 缓存并重新解析再试一次，而不是直接失败。
//
// 没有这个重试时，缓存里的失效 IP 会被复用直到 TTL 到期
// （实测 15s~5min），表现为「刚启动能访问，几分钟后全部超时」。
func TestRelayRetriesAfterCandidatesFail(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				buf := make([]byte, 4096)
				_, _ = c.Read(buf)
				_, _ = c.Write(fakeServerFlight())
				time.Sleep(200 * time.Millisecond)
			}(conn)
		}
	}()

	addr := ln.Addr().(*net.TCPAddr)
	good := net.ParseIP("127.0.0.1")
	dead := net.ParseIP("192.0.2.1") // TEST-NET-1，必然连不上

	var calls int
	var invalidated []string
	relay := &Relay{
		resolve: func(context.Context, string) ([]net.IP, error) {
			calls++
			if calls == 1 {
				// 首次解析只给一个死 IP（模拟缓存里的失效节点）
				return []net.IP{dead}, nil
			}
			return []net.IP{good}, nil
		},
		invalidate: func(domain string) {
			invalidated = append(invalidated, domain)
		},
		allowed:      NewDomainAllowlist([]string{"github.com"}),
		allowPrivate: true,
	}

	client, server := net.Pipe()
	go relay.handle(server, addr.Port, true)

	if _, err := client.Write(buildTestClientHello(t, "github.com")); err != nil {
		t.Fatal(err)
	}
	_ = client.SetReadDeadline(time.Now().Add(8 * time.Second))
	head := make([]byte, 5)
	if _, err := io.ReadFull(client, head); err != nil {
		t.Fatalf("relay did not retry with a fresh resolution: %v", err)
	}
	if head[0] != 0x16 {
		t.Fatalf("expected a TLS handshake record, got %x", head[0])
	}
	if calls < 2 {
		t.Fatalf("expected the relay to re-resolve, resolve called %d time(s)", calls)
	}
	if len(invalidated) == 0 || invalidated[0] != "github.com" {
		t.Fatalf("expected the DNS cache for github.com to be invalidated, got %v", invalidated)
	}
	client.Close()
}

// TestPinnedIPsLookup 验证严格绑定只做精确域名匹配。
func TestPinnedIPsLookup(t *testing.T) {
	pinned := NewPinnedIPs()
	pinned.Add("github.com", "140.82.113.3")
	pinned.Add("raw.githubusercontent.com", "185.199.110.133")
	// 重复 IP 应去重
	pinned.Add("github.com", "140.82.113.3")

	got := pinned.Lookup("github.com")
	if len(got) != 1 || !got[0].Equal(net.ParseIP("140.82.113.3")) {
		t.Fatalf("expected one bound address for github.com, got %v", got)
	}
	if len(pinned.Lookup("api.github.com")) != 0 {
		t.Fatal("pinned lookup must be exact-match only, no suffix matching")
	}
	if !pinned.Lookup("GitHub.COM.")[0].Equal(net.ParseIP("140.82.113.3")) {
		t.Fatal("domain must be normalised (lowercase, no trailing dot)")
	}
	if pinned.Len() != 2 {
		t.Fatalf("expected 2 domains, got %d", pinned.Len())
	}
}

// TestPinnedIPsIgnoresMalformed 验证非法条目被忽略且不会 panic。
func TestPinnedIPsIgnoresMalformed(t *testing.T) {
	pinned := NewPinnedIPs()
	pinned.Add("", "1.2.3.4")
	pinned.Add("github.com", "")
	pinned.Add("github.com", "not-an-ip")
	pinned.Add("github.com", "::1") // IPv6 不是本中继支持的候选

	if pinned.Len() != 0 {
		t.Fatalf("malformed entries must be ignored, got %d domain(s)", pinned.Len())
	}
	var nilPinned *PinnedIPs
	if len(nilPinned.Lookup("github.com")) != 0 {
		t.Fatal("nil pinned must return nothing")
	}
	if nilPinned.Len() != 0 {
		t.Fatal("nil pinned must report zero domains")
	}
	nilPinned.Add("github.com", "1.2.3.4") // 必须不 panic
}

// TestLoadPinnedFile 验证文件解析与去重。
func TestLoadPinnedFile(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "pinned.txt")
	content := "# comment\n\n" +
		"github.com 140.82.113.3\n" +
		"github.com 20.205.243.166  # inline comment\n" +
		"raw.githubusercontent.com 185.199.110.133\n" +
		"malformed\n" +
		"only-domain\n"
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}
	pinned, err := loadPinnedFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if pinned.Len() != 2 {
		t.Fatalf("expected 2 domains, got %d", pinned.Len())
	}
	if len(pinned.Lookup("github.com")) != 2 {
		t.Fatalf("expected both github.com addresses to be kept, got %v", pinned.Lookup("github.com"))
	}
}

// TestDialPinnedUsesBoundAddressInOrder 验证按绑定顺序连接且不并发。
func TestDialPinnedUsesBoundAddressInOrder(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				buf := make([]byte, 4096)
				_, _ = c.Read(buf)
				_, _ = c.Write(fakeServerFlight())
			}(conn)
		}
	}()

	addr := ln.Addr().(*net.TCPAddr)
	// 第一个地址必然连不上，验证会顺序回退到第二个。
	dead := net.ParseIP("127.0.0.2")
	conn, err := dialPinned(context.Background(), []net.IP{dead, addr.IP}, addr.Port,
		[]byte("hello"), true, nil, "github.com")
	if err != nil {
		t.Fatalf("expected fallback to the second bound address, got %v", err)
	}
	conn.Close()
}

// TestDialPinnedFailsWhenAllUnavailable 验证全部绑定的地址都不可用时必须失败。
func TestDialPinnedFailsWhenAllUnavailable(t *testing.T) {
	dead := net.ParseIP("192.0.2.1") // TEST-NET-1
	conn, err := dialPinned(context.Background(), []net.IP{dead}, 443,
		[]byte("hello"), false, nil, "github.com")
	if err == nil {
		conn.Close()
		t.Fatal("expected failure when no bound address is reachable")
	}
}

// TestDialPinnedSkipsDenied 验证拒绝列表在非优选模式下依然生效。
func TestDialPinnedSkipsDenied(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				buf := make([]byte, 4096)
				_, _ = c.Read(buf)
				_, _ = c.Write(fakeServerFlight())
			}(conn)
		}
	}()

	addr := ln.Addr().(*net.TCPAddr)
	denied := NewDeniedIPs()
	denied.Add("github.com", "127.0.0.2")

	conn, err := dialPinned(context.Background(),
		[]net.IP{net.ParseIP("127.0.0.2"), addr.IP}, addr.Port,
		[]byte("hello"), true, denied, "github.com")
	if err != nil {
		t.Fatalf("expected the non-denied bound address to be used, got %v", err)
	}
	conn.Close()
}

func TestRelayPinnedHTTPForwardsRequest(t *testing.T) {
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, req *http.Request) {
		body, err := io.ReadAll(req.Body)
		if err != nil || req.Host != "github.com" || req.Method != "POST" || string(body) != "hello" {
			http.Error(w, "unexpected request", http.StatusBadRequest)
			return
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer upstream.Close()
	addr := upstream.Listener.Addr().(*net.TCPAddr)
	pinned := NewPinnedIPs()
	pinned.Add("github.com", addr.IP.String())
	relay := &Relay{pinned: pinned, allowPrivate: true}

	client, server := net.Pipe()
	defer client.Close()
	go relay.handle(server, addr.Port, false)
	_ = client.SetDeadline(time.Now().Add(5 * time.Second))
	if _, err := io.WriteString(client, "POST / HTTP/1.1\r\nHost: github.com\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello"); err != nil {
		t.Fatal(err)
	}
	resp, err := http.ReadResponse(bufio.NewReader(client), nil)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusNoContent {
		t.Fatalf("unexpected response: %s", resp.Status)
	}
}

// TestRelayNonOptimalSkipsResolution 验证非优选模式完全不调用解析器。
func TestRelayNonOptimalSkipsResolution(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				buf := make([]byte, 4096)
				_, _ = c.Read(buf)
				_, _ = c.Write(fakeServerFlight())
				_, _ = c.Write(tlsRecord(0x17, []byte("served-by-pinned-upstream")))
			}(conn)
		}
	}()

	addr := ln.Addr().(*net.TCPAddr)
	pinned := NewPinnedIPs()
	pinned.Add("github.com", addr.IP.String())

	var resolveCalls int
	relay := &Relay{
		resolve: func(context.Context, string) ([]net.IP, error) {
			resolveCalls++
			return nil, errors.New("resolver must not be consulted in non-optimal mode")
		},
		allowed:      NewDomainAllowlist([]string{"github.com"}),
		allowPrivate: true,
		pinned:       pinned,
	}

	client, server := net.Pipe()
	go relay.handle(server, addr.Port, true)

	if _, err := client.Write(buildTestClientHello(t, "github.com")); err != nil {
		t.Fatal(err)
	}
	_ = client.SetReadDeadline(time.Now().Add(8 * time.Second))
	// probeUpstream 会把验证用的 TLS record header 一起交给转发逻辑，
	// 所以客户端第一次 Read 拿到的是那 5 个字节，payload 在它后面。
	var got []byte
	tmp := make([]byte, 64)
	for {
		n, rerr := client.Read(tmp)
		got = append(got, tmp[:n]...)
		if rerr != nil || strings.Contains(string(got), "served-by-pinned-upstream") {
			break
		}
	}
	if !strings.Contains(string(got), "served-by-pinned-upstream") {
		t.Fatalf("unexpected upstream payload: %q", string(got))
	}
	if resolveCalls != 0 {
		t.Fatalf("non-optimal mode must not resolve, resolver called %d time(s)", resolveCalls)
	}
	client.Close()
}

// TestRelayNonOptimalRejectsUnboundDomain 验证未绑定的域名必须直接拒绝。
func TestRelayNonOptimalRejectsUnboundDomain(t *testing.T) {
	pinned := NewPinnedIPs()
	pinned.Add("github.com", "140.82.113.3")

	relay := &Relay{
		resolve: func(context.Context, string) ([]net.IP, error) {
			t.Error("resolver must not be consulted")
			return nil, nil
		},
		allowed:      NewDomainAllowlist([]string{"github.com", "api.github.com"}),
		allowPrivate: true,
		pinned:       pinned,
	}

	client, server := net.Pipe()
	done := make(chan struct{})
	go func() {
		relay.handle(server, 443, true)
		close(done)
	}()

	if _, err := client.Write(buildTestClientHello(t, "api.github.com")); err != nil {
		t.Fatal(err)
	}
	_ = client.SetReadDeadline(time.Now().Add(5 * time.Second))
	buf := make([]byte, 16)
	if _, err := client.Read(buf); err == nil {
		t.Fatal("expected an unbound domain to be rejected without any response")
	}
	client.Close()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("relay did not close the connection for an unbound domain")
	}
}

// TestDeniedIPsPerDomain 验证拒绝列表的「按域名」语义。
// 185.199.108.133 对 github.com 会返回 "500 Domain Not Found"，必须排除；
// 但它对 avatars / raw 是正常工作的，全局封禁会打掉图片资源。
func TestDeniedIPsPerDomain(t *testing.T) {
	denied := NewDeniedIPs()
	denied.Add("github.com", "185.199.108.133")

	if !denied.Denies("github.com", "185.199.108.133") {
		t.Fatal("expected github.com to be denied for 185.199.108.133")
	}
	if denied.Denies("avatars.githubusercontent.com", "185.199.108.133") {
		t.Fatal("per-domain rule must not affect other domains")
	}
	if denied.Denies("github.com", "20.205.243.166") {
		t.Fatal("unrelated addresses must not be denied")
	}
	// 域名大小写与尾点必须归一化
	if !denied.Denies("GitHub.COM.", "185.199.108.133") {
		t.Fatal("domain matching must be case-insensitive and ignore the trailing dot")
	}
}

// TestDeniedIPsGlobal 验证不带域名的规则对所有域名生效。
func TestDeniedIPsGlobal(t *testing.T) {
	denied := NewDeniedIPs()
	denied.Add("", "185.199.108.133")
	denied.Add("*", "185.199.111.133")

	for _, domain := range []string{"github.com", "raw.githubusercontent.com", "avatars.githubusercontent.com"} {
		if !denied.Denies(domain, "185.199.108.133") {
			t.Fatalf("expected global rule to apply to %s", domain)
		}
		if !denied.Denies(domain, "185.199.111.133") {
			t.Fatalf("expected wildcard rule to apply to %s", domain)
		}
	}
	if denied.Len() != 2 {
		t.Fatalf("expected 2 rules, got %d", denied.Len())
	}
}

// TestDeniedIPsNilIsSafe 验证空指针不 panic —— 拒绝列表是可选的。
func TestDeniedIPsNilIsSafe(t *testing.T) {
	var denied *DeniedIPs
	if denied.Denies("github.com", "185.199.108.133") {
		t.Fatal("nil deny list must not deny anything")
	}
	if denied.Len() != 0 {
		t.Fatal("nil deny list must report zero rules")
	}
	denied.Add("github.com", "1.2.3.4") // 必须不 panic
}

// TestLoadDenyFile 验证文件解析：单列=全局，双列=按域名，注释与空行忽略。
func TestLoadDenyFile(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "deny.txt")
	content := "# comment line\n" +
		"\n" +
		"185.199.108.133\n" +
		"github.com 185.199.111.133  # inline comment\n" +
		"  raw.githubusercontent.com   185.199.109.133  \n" +
		"not-an-ip\n" +
		"github.com\n"
	if err := os.WriteFile(path, []byte(content), 0o600); err != nil {
		t.Fatal(err)
	}

	denied, err := loadDenyFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if !denied.Denies("anything.example.com", "185.199.108.133") {
		t.Fatal("single-column entry must be global")
	}
	if !denied.Denies("github.com", "185.199.111.133") {
		t.Fatal("two-column entry must apply to its domain")
	}
	if denied.Denies("api.github.com", "185.199.111.133") {
		t.Fatal("two-column entry must not leak to other domains")
	}
	if !denied.Denies("raw.githubusercontent.com", "185.199.109.133") {
		t.Fatal("whitespace around fields must be tolerated")
	}
	if denied.Len() != 3 {
		t.Fatalf("expected 3 valid rules (malformed lines ignored), got %d", denied.Len())
	}
}

// TestDialUpstreamSkipsDeniedIP 验证被拒绝的地址永远不会成为上游，
// 即使它是唯一候选也要失败而不是绕过。
func TestDialUpstreamSkipsDeniedIP(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				buf := make([]byte, 4096)
				_, _ = c.Read(buf)
				_, _ = c.Write(fakeServerFlight())
				time.Sleep(200 * time.Millisecond)
			}(conn)
		}
	}()

	addr := ln.Addr().(*net.TCPAddr)
	denied := NewDeniedIPs()
	denied.Add("github.com", addr.IP.String())

	conn, err := dialUpstream(context.Background(), "github.com",
		[]net.IP{addr.IP}, addr.Port, []byte("hello"), true, denied)
	if err == nil {
		conn.Close()
		t.Fatal("a denied address must never be used, even as the only candidate")
	}
}

// TestDialUpstreamUsesNonDeniedCandidate 验证被拒绝的地址被跳过后，
// 其余候选仍能正常建立连接。
func TestDialUpstreamUsesNonDeniedCandidate(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer ln.Close()
	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				buf := make([]byte, 4096)
				_, _ = c.Read(buf)
				_, _ = c.Write(fakeServerFlight())
				time.Sleep(200 * time.Millisecond)
			}(conn)
		}
	}()

	addr := ln.Addr().(*net.TCPAddr)
	denied := NewDeniedIPs()
	denied.Add("github.com", "127.0.0.2") // 同网段但不在监听

	conn, err := dialUpstream(context.Background(), "github.com",
		[]net.IP{net.ParseIP("127.0.0.2"), addr.IP}, addr.Port, []byte("hello"), true, denied)
	if err != nil {
		t.Fatalf("expected the non-denied candidate to be used, got %v", err)
	}
	conn.Close()
}
