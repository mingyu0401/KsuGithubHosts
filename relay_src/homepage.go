package main

import (
	"context"
	"fmt"
	"io"
	"net"
	"net/http"
	"sync"
	"time"
)

func isHomepage(domain string, port int) bool {
	return domain == "github.com" && port == 443
}

type homepageCheck struct {
	done chan struct{}
	err  error
}

var homepageChecks sync.Map

// Verify a fresh HTTPS response independently before handing the original
// ClientHello to a candidate. Concurrent connections share the short check.
func verifyHomepageCandidate(ctx context.Context, key string, ip net.IP) error {
	if isKnownGood(key, ip) {
		return nil
	}
	check := &homepageCheck{done: make(chan struct{})}
	value, loaded := homepageChecks.LoadOrStore(ipKey(key, ip), check)
	if loaded {
		check = value.(*homepageCheck)
	} else {
		go func() {
			probeContext, cancel := context.WithTimeout(context.Background(), 8*time.Second)
			defer cancel()
			check.err = probeHomepage(probeContext, ip)
			if check.err == nil {
				markGood(key, ip)
			}
			close(check.done)
			homepageChecks.Delete(ipKey(key, ip))
		}()
	}
	select {
	case <-ctx.Done():
		return ctx.Err()
	case <-check.done:
		return check.err
	}
}

func probeHomepage(ctx context.Context, ip net.IP) error {
	dialer := net.Dialer{Timeout: 4 * time.Second}
	transport := &http.Transport{
		DialContext: func(ctx context.Context, network, address string) (net.Conn, error) {
			return dialer.DialContext(ctx, network, net.JoinHostPort(ip.String(), "443"))
		},
		DisableKeepAlives: true,
		ForceAttemptHTTP2: true,
	}
	defer transport.CloseIdleConnections()
	client := &http.Client{
		Transport: transport,
		CheckRedirect: func(*http.Request, []*http.Request) error {
			return http.ErrUseLastResponse
		},
	}
	request, err := http.NewRequestWithContext(ctx, http.MethodGet, "https://github.com/", nil)
	if err != nil {
		return err
	}
	request.Header.Set("Range", "bytes=0-32767")
	response, err := client.Do(request)
	if err != nil {
		return err
	}
	defer response.Body.Close()
	if response.StatusCode < 200 || response.StatusCode >= 400 {
		return fmt.Errorf("homepage returned HTTP %d", response.StatusCode)
	}
	if response.StatusCode < 300 {
		received, err := io.CopyN(io.Discard, response.Body, 32*1024)
		if err != nil && (err != io.EOF || received == 0) {
			return fmt.Errorf("homepage body: %w", err)
		}
	}
	return nil
}
