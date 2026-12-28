package main

import (
	"bytes"
	"context"
	"crypto/tls"
	"io"
	"net"
	"net/http"
	"net/http/httptest"
	"net/url"
	"sync/atomic"
	"testing"
	"time"
)

// Fixed, so that kernel buffers do not hide what the proxy itself holds on to.
const socketBuffer = 32 << 10

// Returns the proxy, and the host:port of the backend behind it.
func start(t *testing.T, h http.HandlerFunc) (*httptest.Server, string) {
	t.Helper()
	backend := httptest.NewUnstartedServer(h)
	backend.EnableHTTP2 = true
	backend.StartTLS()
	t.Cleanup(backend.Close)

	target, _ := url.Parse(backend.URL)
	transport := newTransport()
	transport.TLSClientConfig = &tls.Config{RootCAs: backend.Client().Transport.(*http.Transport).TLSClientConfig.RootCAs}
	proxy := httptest.NewUnstartedServer(newProxy(target, transport))
	proxy.Config.ConnContext = func(ctx context.Context, c net.Conn) context.Context {
		c.(*net.TCPConn).SetWriteBuffer(socketBuffer)
		return ctx
	}
	proxy.Start()
	t.Cleanup(proxy.Close)
	return proxy, target.Host
}

func TestParse(t *testing.T) {
	port, target, err := parse("5000:app.fly.dev")
	if err != nil || port != 5000 || target.String() != "https://app.fly.dev" {
		t.Fatalf("got %d %v %v", port, target, err)
	}
	for _, bad := range []string{"", "5000", "5000:", "x:host", "70000:host", "5000:host:443"} {
		if _, _, err := parse(bad); err == nil {
			t.Errorf("%q was accepted", bad)
		}
	}
}

func TestKeepsForwardedHost(t *testing.T) {
	proxy, backendHost := start(t, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Saw", r.Header.Get("X-Forwarded-Host"))
		w.Header().Set("Proto", r.Proto)
		w.Header().Set("Saw-Host", r.Host)
	})
	for _, want := range []string{"changelog.com", ""} {
		req, _ := http.NewRequest("GET", proxy.URL, nil)
		if want != "" {
			req.Header.Set("X-Forwarded-Host", want)
		}
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		res.Body.Close()
		if got := res.Header.Get("Saw"); got != want {
			t.Errorf("backend saw X-Forwarded-Host %q, want %q", got, want)
		}
		if res.Header.Get("Proto") != "HTTP/2.0" || res.Header.Get("Saw-Host") != backendHost {
			t.Errorf("want HTTP/2.0 and host %s, got %v", backendHost, res.Header)
		}
	}
}

// A backend must stop sending when nobody reads the response.
func TestDoesNotBufferSlowDownloads(t *testing.T) {
	var sent atomic.Int64
	proxy, _ := start(t, func(w http.ResponseWriter, r *http.Request) {
		chunk := make([]byte, 32<<10)
		for r.Context().Err() == nil {
			n, err := w.Write(chunk)
			sent.Add(int64(n))
			if err != nil {
				return
			}
		}
	})

	const downloads = 20
	for range downloads {
		tr := &http.Transport{DialContext: func(ctx context.Context, network, addr string) (net.Conn, error) {
			c, err := (&net.Dialer{}).DialContext(ctx, network, addr)
			if err == nil {
				c.(*net.TCPConn).SetReadBuffer(socketBuffer)
			}
			return c, err
		}}
		res, err := (&http.Client{Transport: tr}).Get(proxy.URL)
		if err != nil {
			t.Fatal(err)
		}
		defer tr.CloseIdleConnections()
		defer res.Body.Close()
	}

	// wait until the backend has been stalled for a while
	deadline := time.Now().Add(20 * time.Second)
	for last := int64(-1); last != sent.Load(); time.Sleep(700 * time.Millisecond) {
		if time.Now().After(deadline) {
			t.Fatal("the backend never stopped sending")
		}
		last = sent.Load()
	}
	per := sent.Load() / downloads
	t.Logf("backend sent %dKiB per unread download", per>>10)
	if max := int64(1 << 20); per > max {
		t.Errorf("backend sent %dKiB per unread download, want at most %dKiB", per>>10, max>>10)
	}
}

func TestStreamsAndRanges(t *testing.T) {
	body := bytes.Repeat([]byte("0123456789abcdef"), 1<<18)
	proxy, _ := start(t, func(w http.ResponseWriter, r *http.Request) {
		http.ServeContent(w, r, "a.mp3", time.Unix(1, 0), bytes.NewReader(body))
	})
	for rng, want := range map[string][]byte{"": body, "bytes=1000-1999": body[1000:2000], "bytes=-10": body[len(body)-10:]} {
		req, _ := http.NewRequest("GET", proxy.URL, nil)
		if rng != "" {
			req.Header.Set("Range", rng)
		}
		res, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatal(err)
		}
		got, _ := io.ReadAll(res.Body)
		res.Body.Close()
		if !bytes.Equal(got, want) {
			t.Errorf("range %q: got %d bytes, want %d", rng, len(got), len(want))
		}
	}
}
