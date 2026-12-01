package main

import (
	"io"
	"net/http"
	"net/http/httptest"
	"net/url"
	"testing"
	"time"

	"github.com/stripe/smokescreen/pkg/smokescreen"
	"github.com/stripe/smokescreen/pkg/smokescreen/conntrack"
)

// A loopback server's streamed response reaches the client as it streams, when the client asks
// the proxy for an http:// URL, as curl does with HTTP_PROXY set: a plain forwarded request.
func TestProxyStreamsAForwardedLoopbackResponse(t *testing.T) {
	const event = "data: first\n\n"
	server := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/event-stream")
		io.WriteString(w, event)
		w.(http.Flusher).Flush()
		<-r.Context().Done()
	}))
	defer server.Close()

	conf := smokescreen.NewConfig()
	conf.AcceptResponseHandler = streamUnsizedResponse
	if err := conf.SetAllowAddresses([]string{server.Listener.Addr().String()}); err != nil {
		t.Fatal(err)
	}
	conf.ConnTracker = conntrack.NewTracker(conf.IdleTimeout, conf.MetricsClient, conf.Log, conf.ShuttingDown, nil)
	proxy := httptest.NewServer(smokescreen.BuildProxy(conf))
	defer proxy.Close()

	proxyURL, err := url.Parse(proxy.URL)
	if err != nil {
		t.Fatal(err)
	}

	client := &http.Client{
		Transport: &http.Transport{Proxy: http.ProxyURL(proxyURL)},
		Timeout:   3 * time.Second,
	}
	defer client.CloseIdleConnections()

	resp, err := client.Get(server.URL)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	if resp.StatusCode != http.StatusOK {
		t.Fatalf("GET: status %s", resp.Status)
	}
	got := make([]byte, len(event))
	if _, err := io.ReadFull(resp.Body, got); err != nil {
		t.Fatalf("reading the first event while the upstream response is open: %v", err)
	}
	if string(got) != event {
		t.Fatalf("first event = %q, want %q", got, event)
	}
}
