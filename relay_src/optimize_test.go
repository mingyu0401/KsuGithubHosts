package main

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"fmt"
	"math/big"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// selfSignedCert 生成一张自签证书，仅用于测试里的假上游。
// 优选引擎验证时用 InsecureSkipVerify，因此证书内容不重要。
func selfSignedCert() (tls.Certificate, error) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		return tls.Certificate{}, err
	}
	template := x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "test"},
		NotBefore:             time.Now().Add(-time.Hour),
		NotAfter:              time.Now().Add(time.Hour),
		KeyUsage:              x509.KeyUsageDigitalSignature | x509.KeyUsageCertSign,
		ExtKeyUsage:           []x509.ExtKeyUsage{x509.ExtKeyUsageServerAuth},
		IPAddresses:           []net.IP{net.ParseIP("127.0.0.1")},
		DNSNames:              []string{"github.com", "raw.githubusercontent.com"},
		IsCA:                  true,
		BasicConstraintsValid: true,
	}
	der, err := x509.CreateCertificate(rand.Reader, &template, &template, &key.PublicKey, key)
	if err != nil {
		return tls.Certificate{}, err
	}
	return tls.Certificate{Certificate: [][]byte{der}, PrivateKey: key}, nil
}

// startFakeUpstream 起一个 TLS 服务端，可配置响应行为。
// 用自签证书 + InsecureSkipVerify 的客户端能正常握手。
func startFakeUpstream(t *testing.T, respond func(conn *tls.Conn)) (net.IP, int) {
	t.Helper()

	cert, err := selfSignedCert()
	if err != nil {
		t.Fatal(err)
	}
	ln, err := tls.Listen("tcp", "127.0.0.1:0", &tls.Config{Certificates: []tls.Certificate{cert}})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { ln.Close() })

	go func() {
		for {
			conn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(c net.Conn) {
				defer c.Close()
				tlsConn, ok := c.(*tls.Conn)
				if !ok {
					return
				}
				_ = tlsConn.SetDeadline(time.Now().Add(3 * time.Second))
				if err := tlsConn.Handshake(); err != nil {
					return
				}
				buf := make([]byte, 4096)
				_, _ = tlsConn.Read(buf)
				respond(tlsConn)
			}(conn)
		}
	}()

	addr := ln.Addr().(*net.TCPAddr)
	return addr.IP, addr.Port
}

func writeCandidates(t *testing.T, lines string) string {
	t.Helper()
	path := filepath.Join(t.TempDir(), "candidates.txt")
	if err := os.WriteFile(path, []byte(lines), 0o600); err != nil {
		t.Fatal(err)
	}
	return path
}

func readResult(t *testing.T, path string) []string {
	t.Helper()
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatal(err)
	}
	out := []string{}
	for _, line := range strings.Split(string(data), "\n") {
		line = strings.TrimSpace(line)
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		out = append(out, line)
	}
	return out
}

// TestLoadCandidateFileGroupsByDomain 验证分组、去重与顺序保留。
func TestLoadCandidateFileGroupsByDomain(t *testing.T) {
	path := writeCandidates(t, "# comment\n"+
		"github.com 20.205.243.166\n"+
		"raw.githubusercontent.com 185.199.110.133\n"+
		"github.com 140.82.114.4\n"+
		"github.com 20.205.243.166\n"+ // 重复，应去重
		"malformed\n"+
		"github.com not-an-ip\n"+
		"github.com ::1\n"+ // IPv6 不支持，应丢弃
		"github.com 20.205.243.166 # 行内注释\n")

	order, byDomain, err := loadCandidateFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if len(order) != 2 {
		t.Fatalf("expected 2 domains in first-seen order, got %v", order)
	}
	if order[0] != "github.com" || order[1] != "raw.githubusercontent.com" {
		t.Fatalf("domain order must follow first appearance, got %v", order)
	}
	if got := byDomain["github.com"]; len(got) != 2 {
		t.Fatalf("expected 2 deduplicated IPv4 addresses for github.com, got %v", got)
	}
	if got := byDomain["github.com"]; !got[0].Equal(net.ParseIP("20.205.243.166")) {
		t.Fatalf("address order must be preserved, got %v", got)
	}
}

// TestLoadCandidateFileNormalisesDomain 验证大小写与尾点归一化。
func TestLoadCandidateFileNormalisesDomain(t *testing.T) {
	path := writeCandidates(t, "GitHub.COM. 20.205.243.166\n")
	_, byDomain, err := loadCandidateFile(path)
	if err != nil {
		t.Fatal(err)
	}
	if _, ok := byDomain["github.com"]; !ok {
		t.Fatalf("domain must be normalised, got keys %v", byDomain)
	}
}

// TestLoadCandidateFileMissing 验证文件不存在时必须报错。
func TestLoadCandidateFileMissing(t *testing.T) {
	if _, _, err := loadCandidateFile(filepath.Join(t.TempDir(), "nope.txt")); err == nil {
		t.Fatal("expected an error for a missing candidate file")
	}
}

// TestVerifyServesDomainAccepts 验证正常 HTTP 响应被判为可用。
func TestVerifyServesDomainAccepts(t *testing.T) {
	ip, port := startFakeUpstream(t, func(conn *tls.Conn) {
		_, _ = conn.Write([]byte("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"))
	})

	if err := verifyServesDomain(context.Background(), "github.com", ip, port, 3*time.Second); err != nil {
		t.Fatalf("a node answering with a normal HTTP response must verify, got %v", err)
	}
}

// TestVerifyServesDomainRejectsFastlyError 验证 Fastly unknown domain 被拒。
// 这是优选必须拦住的情况：TLS 握手成功、证书也匹配，但节点不服务该域名。
func TestVerifyServesDomainRejectsFastlyError(t *testing.T) {
	ip, port := startFakeUpstream(t, func(conn *tls.Conn) {
		_, _ = conn.Write([]byte("HTTP/1.1 500 Domain Not Found\r\nContent-Length: 20\r\n\r\n" +
			"Fastly error: unknown domain: github.com"))
	})

	err := verifyServesDomain(context.Background(), "github.com", ip, port, 3*time.Second)
	if err == nil {
		t.Fatal("a node returning Fastly unknown domain must be rejected")
	}
	if err != errDomainNotServed {
		t.Fatalf("expected errDomainNotServed, got %v", err)
	}
}

// TestVerifyServesDomainRejectsNonHTTP 验证非 HTTP 响应被拒。
func TestVerifyServesDomainRejectsNonHTTP(t *testing.T) {
	ip, port := startFakeUpstream(t, func(conn *tls.Conn) {
		_, _ = conn.Write([]byte("garbage not http at all"))
	})

	if err := verifyServesDomain(context.Background(), "github.com", ip, port, 3*time.Second); err == nil {
		t.Fatal("a non-HTTP response must be rejected")
	}
}

// TestOptimizeRanksVerifiedFirst 验证排序：验证通过的排前面，未通过的保留在后。
func TestOptimizeRanksVerifiedFirst(t *testing.T) {
	goodIP, goodPort := startFakeUpstream(t, func(conn *tls.Conn) {
		_, _ = conn.Write([]byte("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok"))
	})

	in := writeCandidates(t, fmt.Sprintf(
		"github.com 192.0.2.1\ngithub.com %s\n", goodIP.String()))
	out := filepath.Join(t.TempDir(), "result.txt")

	err := runOptimize(optimizeConfig{
		inPath: in, outPath: out, port: goodPort,
		rounds: 1, timeout: 2 * time.Second, concurrency: 4, allowPrivate: true,
	})
	if err != nil {
		t.Fatal(err)
	}

	rows := readResult(t, out)
	if len(rows) != 2 {
		t.Fatalf("both candidates must be kept, got %v", rows)
	}
	if !strings.Contains(rows[0], goodIP.String()) {
		t.Fatalf("the verified address must rank first, got %v", rows)
	}
	if !strings.Contains(rows[1], "192.0.2.1") {
		t.Fatalf("the unverified address must be kept as fallback, got %v", rows)
	}
}

// TestOptimizeDropsUnreachableDomain 验证全部候选都连不上时仍保留条目。
// 直接丢弃会让该域名彻底不可达，保留至少还有机会。
func TestOptimizeKeepsUnreachableCandidates(t *testing.T) {
	in := writeCandidates(t, "github.com 192.0.2.1\ngithub.com 192.0.2.2\n")
	out := filepath.Join(t.TempDir(), "result.txt")

	err := runOptimize(optimizeConfig{
		inPath: in, outPath: out, port: 443,
		rounds: 1, timeout: time.Second, concurrency: 4,
	})
	if err != nil {
		t.Fatal(err)
	}
	rows := readResult(t, out)
	if len(rows) != 2 {
		t.Fatalf("unreachable candidates must still be written as fallback, got %v", rows)
	}
}

// TestOptimizeRejectsEmptyInput 验证空候选表必须报错而不是写空文件。
func TestOptimizeRejectsEmptyInput(t *testing.T) {
	in := writeCandidates(t, "# nothing usable here\nmalformed\n")
	out := filepath.Join(t.TempDir(), "result.txt")

	err := runOptimize(optimizeConfig{
		inPath: in, outPath: out, port: 443,
		rounds: 1, timeout: time.Second, concurrency: 2,
	})
	if err == nil {
		t.Fatal("an empty candidate file must fail")
	}
	if _, statErr := os.Stat(out); statErr == nil {
		t.Fatal("no result file must be written when optimisation fails")
	}
}

// TestMedianDuration 验证中位数计算。
func TestMedianDuration(t *testing.T) {
	cases := []struct {
		in   []time.Duration
		want time.Duration
	}{
		{nil, 0},
		{[]time.Duration{5 * time.Millisecond}, 5 * time.Millisecond},
		{[]time.Duration{30 * time.Millisecond, 10 * time.Millisecond, 20 * time.Millisecond}, 20 * time.Millisecond},
		{[]time.Duration{40 * time.Millisecond, 10 * time.Millisecond, 30 * time.Millisecond, 20 * time.Millisecond}, 30 * time.Millisecond},
	}
	for _, c := range cases {
		if got := medianDuration(c.in); got != c.want {
			t.Fatalf("medianDuration(%v) = %v, want %v", c.in, got, c.want)
		}
	}
}
