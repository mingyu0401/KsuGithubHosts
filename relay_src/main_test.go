package main

import (
	"bufio"
	"bytes"
	"context"
	"crypto/tls"
	"encoding/binary"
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
