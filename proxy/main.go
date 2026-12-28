// A small HTTP -> HTTPS proxy, so that Varnish can reach TLS backends.
//
// Based on https://github.com/nabsul/tls-exterminator (see LICENSE), with two
// differences:
//   - it keeps X-Forwarded-Host, which the app needs for redirects & robots.txt
//   - its HTTP/2 receive window is 256KiB per response, so that memory stays low
//     when many responses are in flight
package main

import (
	"fmt"
	"log"
	"net/http"
	"net/http/httputil"
	"net/url"
	"os"
	"strconv"
	"strings"
)

const (
	usage                    = "Usage: tls-exterminator <port>:<host>"
	receiveWindowPerResponse = 256 << 10
)

func main() {
	if len(os.Args) != 2 {
		log.Fatal(usage)
	}

	port, target, err := parse(os.Args[1])
	if err != nil {
		log.Fatal(err)
	}

	log.Printf("Starting server at port %d and forwarding to %s", port, target)
	log.Fatal(http.ListenAndServe(fmt.Sprintf(":%d", port), newProxy(target, newTransport())))
}

func parse(config string) (uint16, *url.URL, error) {
	port, host, ok := strings.Cut(config, ":")
	if !ok || host == "" || strings.Contains(host, ":") {
		return 0, nil, fmt.Errorf("invalid config %q. %s", config, usage)
	}

	p, err := strconv.ParseUint(port, 10, 16)
	if err != nil {
		return 0, nil, fmt.Errorf("invalid port %q in config %q", port, config)
	}

	target, err := url.Parse("https://" + host)
	if err != nil {
		return 0, nil, fmt.Errorf("invalid host %q in config %q", host, config)
	}

	return uint16(p), target, nil
}

func newTransport() *http.Transport {
	t := http.DefaultTransport.(*http.Transport).Clone()
	t.HTTP2 = &http.HTTP2Config{MaxReceiveBufferPerStream: receiveWindowPerResponse}
	return t
}

func newProxy(target *url.URL, transport http.RoundTripper) http.Handler {
	return &httputil.ReverseProxy{
		Transport: transport,
		Rewrite: func(r *httputil.ProxyRequest) {
			r.SetURL(target)
			// ReverseProxy removes this header before calling Rewrite
			if host, ok := r.In.Header["X-Forwarded-Host"]; ok {
				r.Out.Header["X-Forwarded-Host"] = host
			}
		},
	}
}
