package core

import (
	"bytes"
	"encoding/base64"
	"errors"
	"io"
	"net/http"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/andybalholm/brotli"
	"github.com/klauspost/compress/zstd"
)

func zstdEncoded(t *testing.T, data []byte, opts ...zstd.EOption) []byte {
	t.Helper()
	var b bytes.Buffer
	w, err := zstd.NewWriter(&b, opts...)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := w.Write(data); err != nil {
		t.Fatal(err)
	}
	if err := w.Close(); err != nil {
		t.Fatal(err)
	}
	return b.Bytes()
}

func brotliEncoded(data []byte) []byte {
	var b bytes.Buffer
	w := brotli.NewWriter(&b)
	_, _ = w.Write(data)
	_ = w.Close()
	return b.Bytes()
}

func TestMitmDecodeContentCodings(t *testing.T) {
	text := `{"ads":[1,2],"ok":true}`
	stacked := brotliEncoded(gzipped(t, text))
	cases := []struct {
		name, coding string
		data         []byte
	}{
		{"zstd", "zstd", zstdEncoded(t, []byte(text))},
		{"zstd upper case", " ZSTD ", zstdEncoded(t, []byte(text))},
		{"gzip then br", "gzip, br", stacked},
		{"identity in the stack", "identity, gzip ,br", stacked},
		{"br then zstd", "br,zstd", zstdEncoded(t, brotliEncoded([]byte(text)))},
	}
	for _, tc := range cases {
		out, supported, err := mitmDecodeContent(tc.data, tc.coding, 1<<20)
		if !supported || err != nil || string(out) != text {
			t.Errorf("%s: %q %v %v", tc.name, out, supported, err)
		}
	}
	// Split over several fields, the codings still apply in field order.
	header := http.Header{"Content-Encoding": {"gzip", "br"}}
	if out, _, err := mitmDecodeContent(stacked, mitmContentCodings(header), 1<<20); err != nil || string(out) != text {
		t.Fatalf("fields: %q %v", out, err)
	}
	for _, coding := range []string{"compress", "zstd, compress", "gzip;q=1"} {
		if _, supported, _ := mitmDecodeContent([]byte("x"), coding, 1<<20); supported {
			t.Errorf("%q counted as supported", coding)
		}
	}
	// The wrong order does not decode.
	if _, supported, err := mitmDecodeContent(stacked, "br, gzip", 1<<20); !supported || err == nil {
		t.Fatalf("wrong order: %v %v", supported, err)
	}
}

// A small stream that claims or unpacks to far more than the limit stops at
// the limit, quickly and without holding the whole.
func TestMitmDecodeContentBombs(t *testing.T) {
	huge := make([]byte, 64<<20)
	for name, data := range map[string][]byte{
		"zstd":         zstdEncoded(t, huge),
		"zstd no size": zstdEncoded(t, huge, zstd.WithSingleSegment(false)),
		"zstd in gzip": gzipped(t, string(zstdEncoded(t, huge))),
	} {
		coding := "zstd"
		if name == "zstd in gzip" {
			coding = "zstd, gzip"
		}
		start := time.Now()
		_, supported, err := mitmDecodeContent(data, coding, 1<<20)
		if !supported || !errors.Is(err, errMitmRewriteBodyTooLarge) {
			t.Errorf("%s (%d bytes): %v %v", name, len(data), supported, err)
		}
		if took := time.Since(start); took > 5*time.Second {
			t.Errorf("%s took %v", name, took)
		}
	}
	// A window over the 8 MiB HTTP's zstd allows is refused, not allocated.
	wide := zstdEncoded(t, bytes.Repeat([]byte("0123456789abcdef"), 2<<20), zstd.WithWindowSize(64<<20), zstd.WithSingleSegment(false))
	if _, _, err := mitmDecodeContent(wide, "zstd", 1<<20); err == nil || errors.Is(err, errMitmRewriteBodyTooLarge) {
		t.Fatalf("wide window: %v", err)
	}
	if _, _, err := mitmDecodeContent([]byte("not zstd"), "zstd", 1<<20); err == nil {
		t.Fatal("corrupt zstd decoded")
	}
}

// The capture view opens zstd, brotli and stacks; a body over the limit, or
// the kept start of one, shows as far as it decodes.
func TestMitmDecodeBodyMoreCodings(t *testing.T) {
	text := strings.Repeat("abc", 1000)
	z := zstdEncoded(t, []byte(text), zstd.WithSingleSegment(false))
	stacked := zstdEncoded(t, gzipped(t, text))
	for name, tc := range map[string]struct {
		data          []byte
		truncated     bool
		coding        string
		limit         int64
		want          string
		wantTruncated bool
	}{
		"zstd":       {z, false, "zstd", 1 << 20, text, false},
		"br":         {brotliEncoded([]byte(text)), false, "br", 1 << 20, text, false},
		"stacked":    {stacked, false, "gzip, zstd", 1 << 20, text, false},
		"over limit": {z, false, "zstd", 10, text[:10], true},
	} {
		out, truncated, encoding := mitmDecodeBody(tc.data, tc.truncated, tc.coding, tc.limit)
		if string(out) != tc.want || truncated != tc.wantTruncated || encoding != "" {
			t.Errorf("%s: %q %v %q", name, out, truncated, encoding)
		}
	}
	// Cut at the limit, the outer coding leaves the inner one a kept start.
	if out, truncated, encoding := mitmDecodeBody(stacked, false, "gzip, zstd", 30); !strings.HasPrefix(text, string(out)) || !truncated || encoding != "" {
		t.Errorf("stack over limit: %q %v %q", out, truncated, encoding)
	}
	big := make([]byte, 256<<10)
	for i := range big {
		big[i] = byte(i * 7919 >> 3)
	}
	kept := zstdEncoded(t, big, zstd.WithSingleSegment(false))
	kept = kept[:len(kept)/2]
	out, truncated, encoding := mitmDecodeBody(kept, true, "zstd", 1<<20)
	if !bytes.HasPrefix(big, out) || !truncated || encoding != "" {
		t.Fatalf("kept start: %d %v %q", len(out), truncated, encoding)
	}
	if out, _, encoding := mitmDecodeBody([]byte("x"), false, "zstd, compress", 1<<20); string(out) != "x" || encoding != "zstd, compress" {
		t.Fatalf("unknown in stack: %q %q", out, encoding)
	}
}

func TestMitmNarrowAcceptEncoding(t *testing.T) {
	for _, tc := range []struct {
		in   []string
		want []string
	}{
		{nil, nil},
		{[]string{"gzip, deflate, br, zstd"}, []string{"gzip, deflate, br, zstd"}},
		{[]string{"gzip, deflate, br, zstd, dcb, dcz"}, []string{"gzip, deflate, br, zstd"}},
		{[]string{"br;q=1.0, compress;q=0.5, identity;q=0.1"}, []string{"br;q=1.0, identity;q=0.1"}},
		{[]string{"gzip", "x-new, ZSTD;q=0.9"}, []string{"gzip, ZSTD;q=0.9"}},
		{[]string{"*"}, []string{"identity"}},
		{[]string{"compress, x-new"}, []string{"identity"}},
	} {
		header := http.Header{}
		if tc.in != nil {
			header["Accept-Encoding"] = tc.in
		}
		mitmNarrowAcceptEncoding(header)
		got := header["Accept-Encoding"]
		if strings.Join(got, "|") != strings.Join(tc.want, "|") || (got == nil) != (tc.want == nil) {
			t.Errorf("%q: %q, want %q", tc.in, got, tc.want)
		}
	}
}

// Accept-Encoding is narrowed only for a request whose response body a rule
// will read: a response Body Rewrite or a requires-body response script.
func TestMitmRewriteNarrowsAcceptEncodingOnlyWhenNeeded(t *testing.T) {
	names := withMitmScripts(t, `$done({})`, `$done({})`)
	previous, runtime := mitmRewrite.Load(), mitmState.Load()
	t.Cleanup(func() { mitmRewrite.Store(previous); mitmState.Store(runtime) })
	mitmRewrite.Store(nil)
	installMitmRewrite(&MitmSetup{
		Enable: true,
		Rewrite: []MitmRewriteRule{
			rwRule("ads", mitmSectionBody, `http-response ^https:\/\/a\.com\/body "ads" "x"`),
			rwRule("form", mitmSectionBody, `http-request ^https:\/\/a\.com\/req a b`),
			rwRule("hdr", mitmSectionHeader, `http-response ^https:\/\/a\.com\/ header-del X-A`),
			rwRule("v", mitmSectionURL, `^https:\/\/a\.com\/old\/(.*) https://a.com/body/$1 header`),
		},
		Script: []MitmScriptRule{
			{ID: "s1", Line: `s1 = type=http-response,pattern=^https:\/\/a\.com\/script,requires-body=1,script-path=` + names[0]},
			{ID: "s2", Line: `s2 = type=http-response,pattern=^https:\/\/a\.com\/headers,script-path=` + names[1]},
		},
	})
	const offered = "gzip, deflate, br, zstd, dcz"
	for path, narrowed := range map[string]bool{
		"/body/1":    true,
		"/old/1":     true, // rewritten to /body/1 before it goes out
		"/script":    true,
		"/headers":   false,
		"/req":       false,
		"/elsewhere": false,
	} {
		x := mitmRewriteBegin("https", "a.com", 0, path, false)
		header := http.Header{"Accept-Encoding": {offered}}
		x.request(header)
		want := offered
		if narrowed {
			want = "gzip, deflate, br, zstd"
		}
		if got := header.Get("Accept-Encoding"); got != want {
			t.Errorf("%s: %q, want %q", path, got, want)
		}
		for _, hit := range x.hits {
			if hit.Skipped != "" || hit.Phase == "response" {
				t.Errorf("%s: asking recorded %+v", path, hit)
			}
		}
	}
	x := mitmRewriteBegin("https", "a.com", 0, "/body/1", false)
	header := http.Header{}
	x.request(header)
	if _, present := header["Accept-Encoding"]; present {
		t.Fatalf("added %q", header.Get("Accept-Encoding"))
	}
}

// A zstd response is rewritten end to end, sent on decoded with its new
// length; the site was asked only for codings Flash undoes; an unknown
// coding still passes unchanged, the skip naming it.
func TestMitmRewriteHTTP1ZstdResponse(t *testing.T) {
	withMitmCapture(t, mitmDefaultCaptureLimits)
	withMitmRewrite(t, 0, rwRule("ads", mitmSectionBody, `http-response ^https?:\/\/example\.com\/ "ads":\[.*?\] "ads":[]`))
	var mu sync.Mutex
	var asked []string
	h := startRewriteH1(t, false, func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		asked = append(asked, r.Header.Get("Accept-Encoding"))
		mu.Unlock()
		w.Header().Set("Content-Type", "application/json")
		body := []byte(`{"ads":[1,2],"ok":true}`)
		switch r.URL.Path {
		case "/z":
			w.Header().Set("Content-Encoding", "zstd")
			body = zstdEncoded(t, body, zstd.WithSingleSegment(false))
		case "/stack":
			w.Header()["Content-Encoding"] = []string{"gzip", "zstd"}
			body = zstdEncoded(t, gzipped(t, string(body)))
		case "/unknown":
			w.Header().Set("Content-Encoding", "x-new")
		}
		_, _ = w.Write(body)
	})
	request := func(path string) string {
		return "GET " + path + " HTTP/1.1\r\nHost: example.com\r\nAccept-Encoding: gzip, br, zstd, dcz\r\n\r\n"
	}
	for _, path := range []string{"/z", "/stack"} {
		resp, body := h.do(t, request(path))
		if body != `{"ads":[],"ok":true}` || resp.ContentLength != int64(len(body)) || resp.Header.Get("Content-Encoding") != "" || len(resp.TransferEncoding) != 0 {
			t.Fatalf("%s: %q %d %v", path, body, resp.ContentLength, resp.Header)
		}
		list := handleMitmExchanges(MitmExchangesParams{ID: "rw-conn"})
		original := handleMitmBody(MitmBodyParams{ID: list.Exchanges[len(list.Exchanges)-1].ID, Response: true, Original: true})
		if original == nil || original.Encoding != "" || !strings.Contains(decodeBase64(t, original.Data), `"ads":[1,2]`) {
			t.Fatalf("%s original: %+v", path, original)
		}
	}
	resp, body := h.do(t, request("/unknown"))
	if body != `{"ads":[1,2],"ok":true}` || resp.Header.Get("Content-Encoding") != "x-new" {
		t.Fatalf("unknown: %q %v", body, resp.Header)
	}
	hits := rewriteHits(t, "rw-conn")
	if len(hits) != 1 || hits[0].Skipped != mitmSkipEncoding || hits[0].Coding != "x-new" {
		t.Fatalf("unknown hits %+v", hits)
	}
	mu.Lock()
	defer mu.Unlock()
	for _, got := range asked {
		if got != "gzip, br, zstd" {
			t.Fatalf("site asked with %q", got)
		}
	}
}

// A requires-body script meets a zstd response decoded; one it cannot
// undo is skipped with the coding named.
func TestMitmScriptZstdResponse(t *testing.T) {
	withMitmCapture(t, mitmDefaultCaptureLimits)
	names := withMitmScripts(t, `$done({body: $response.body.toUpperCase()})`)
	withMitmScriptRules(t, scriptLine("upper", "http-response", "", names[0]+",requires-body=1"))
	h := startRewriteH1(t, false, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain")
		if r.URL.Path == "/unknown" {
			w.Header().Set("Content-Encoding", "x-new")
			_, _ = io.WriteString(w, "abc")
			return
		}
		w.Header().Set("Content-Encoding", "zstd")
		_, _ = w.Write(zstdEncoded(t, []byte("abc")))
	})
	resp, body := h.do(t, get("/z"))
	if body != "ABC" || resp.Header.Get("Content-Encoding") != "" || resp.ContentLength != 3 {
		t.Fatalf("zstd: %q %v", body, resp.Header)
	}
	_, body = h.do(t, get("/unknown"))
	hits := rewriteHits(t, "rw-conn")
	if body != "abc" || len(hits) != 1 || hits[0].Skipped != mitmSkipEncoding || hits[0].Coding != "x-new" {
		t.Fatalf("unknown: %q %+v", body, hits)
	}
}

func decodeBase64(t *testing.T, s string) string {
	t.Helper()
	out, err := base64.StdEncoding.DecodeString(s)
	if err != nil {
		t.Fatal(err)
	}
	return string(out)
}

// A site may ignore Accept-Encoding. With a coding Flash cannot undo, the
// body rules and requires-body scripts are skipped, naming it, and the
// response goes on exactly as it came; rules that need no body (reject,
// map local, header rewrites, a script setting the status) apply as ever.
func TestMitmRewriteUnknownCodingSkipsOnlyBodyRules(t *testing.T) {
	withMitmCapture(t, mitmDefaultCaptureLimits)
	names := withMitmScripts(t,
		`$done({status: 451, headers: Object.assign($response.headers, {'X-Status': 'set'})})`,
		`$done({body: 'never'})`,
	)
	previous, runtime := mitmRewrite.Load(), mitmState.Load()
	t.Cleanup(func() { mitmRewrite.Store(previous); mitmState.Store(runtime) })
	mitmRewrite.Store(nil)
	installMitmRewrite(&MitmSetup{
		Enable: true,
		Rewrite: []MitmRewriteRule{
			rwRule("dict", mitmSectionURL, `^https?:\/\/example\.com\/ad - reject-dict`),
			rwRule("local", mitmSectionMap, `^https?:\/\/example\.com\/local data-type=text data="mock" status-code=403`),
			rwRule("hdr", mitmSectionHeader, `http-response ^https?:\/\/example\.com\/ header-del X-Remove`),
			rwRule("ads", mitmSectionBody, `http-response ^https?:\/\/example\.com\/ "ads":\[.*?\] "ads":[]`),
		},
		Script: []MitmScriptRule{
			{ID: "status", Line: scriptLine("status", "http-response", "", names[0])},
			{ID: "body", Line: scriptLine("body", "http-response", "", names[1]+",requires-body=1")},
		},
	})
	raw := []byte(`{"ads":[1,2]} as the site coded it`)
	h := startRewriteH1(t, false, func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Content-Encoding", "xyz")
		w.Header().Set("X-Remove", "1")
		_, _ = w.Write(raw)
	})
	resp, body := h.do(t, get("/ad"))
	if resp.StatusCode != 200 || body != "{}" {
		t.Fatalf("reject: %d %q", resp.StatusCode, body)
	}
	resp, body = h.do(t, get("/local"))
	if resp.StatusCode != 403 || body != "mock" {
		t.Fatalf("map local: %d %q", resp.StatusCode, body)
	}
	if h.hits.Load() != 0 {
		t.Fatalf("site asked %d times", h.hits.Load())
	}
	resp, body = h.do(t, get("/x"))
	if body != string(raw) || resp.Header.Get("Content-Encoding") != "xyz" || resp.ContentLength != int64(len(raw)) {
		t.Fatalf("body changed: %q %d %v", body, resp.ContentLength, resp.Header)
	}
	if resp.StatusCode != 451 || resp.Header.Get("X-Status") != "set" || resp.Header.Get("X-Remove") != "" {
		t.Fatalf("header rules: %d %v", resp.StatusCode, resp.Header)
	}
	hits := rewriteHits(t, "rw-conn")
	skipped := 0
	for _, hit := range hits {
		switch hit.Rule {
		case "ads", "body":
			if hit.Skipped != mitmSkipEncoding || hit.Coding != "xyz" {
				t.Errorf("%s: %+v", hit.Rule, hit)
			}
			skipped++
		default:
			if hit.Skipped != "" || hit.Coding != "" {
				t.Errorf("%s: %+v", hit.Rule, hit)
			}
		}
	}
	if skipped != 2 || len(hits) != 4 {
		t.Fatalf("hits %+v", hits)
	}
}
