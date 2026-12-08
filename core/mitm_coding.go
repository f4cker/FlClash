package core

import (
	"bytes"
	"compress/flate"
	"compress/gzip"
	"compress/zlib"
	"errors"
	"io"
	"net/http"
	"strings"

	"github.com/andybalholm/brotli"
	"github.com/klauspost/compress/zstd"
)

// RFC 9659 caps the zstd content coding's window at 8 MiB.
const mitmZstdMaxWindow = 8 << 20

var errMitmUnknownCoding = errors.New("content coding Flash does not undo")

func mitmDecodableCoding(coding string) bool {
	switch coding {
	case "gzip", "x-gzip", "deflate", "br", "zstd":
		return true
	}
	return false
}

func mitmContentCodings(header http.Header) string {
	return strings.Join(header.Values("Content-Encoding"), ", ")
}

func mitmParseContentCodings(value string) (codings []string, ok bool) {
	for _, item := range strings.Split(value, ",") {
		coding := strings.ToLower(strings.TrimSpace(item))
		switch {
		case coding == "" || coding == "identity":
		case mitmDecodableCoding(coding):
			codings = append(codings, coding)
		default:
			return nil, false
		}
	}
	return codings, true
}

// Output stops at limit with errMitmRewriteBodyTooLarge whatever the stream
// claims; a failed stream returns what decoded so far with the error.
func mitmDecodeLayer(data []byte, coding string, limit int64) ([]byte, error) {
	var reader io.Reader
	switch coding {
	case "gzip", "x-gzip":
		zr, err := gzip.NewReader(bytes.NewReader(data))
		if err != nil {
			return nil, err
		}
		defer zr.Close()
		reader = zr
	case "deflate":
		// Some servers send raw DEFLATE instead of the zlib stream RFC 9110 names.
		if zr, err := zlib.NewReader(bytes.NewReader(data)); err == nil {
			defer zr.Close()
			reader = zr
		} else {
			fr := flate.NewReader(bytes.NewReader(data))
			defer fr.Close()
			reader = fr
		}
	case "br":
		reader = brotli.NewReader(bytes.NewReader(data))
	case "zstd":
		zr, err := zstd.NewReader(bytes.NewReader(data),
			zstd.WithDecoderConcurrency(1),
			zstd.WithDecoderLowmem(true),
			zstd.WithDecoderMaxWindow(mitmZstdMaxWindow),
			zstd.WithDecoderMaxMemory(max(uint64(limit)+1, mitmZstdMaxWindow)))
		if err != nil {
			return nil, err
		}
		defer zr.Close()
		reader = zr
	default:
		return nil, errMitmUnknownCoding
	}
	var out bytes.Buffer
	n, err := io.Copy(&out, io.LimitReader(reader, limit+1))
	if n > limit {
		out.Truncate(int(limit))
		return out.Bytes(), errMitmRewriteBodyTooLarge
	}
	return out.Bytes(), err
}

// Keeps only codings Flash undoes; an absent field stays absent.
func mitmNarrowAcceptEncoding(header http.Header) {
	values, present := header["Accept-Encoding"]
	if !present {
		return
	}
	var kept []string
	dropped := false
	for _, value := range values {
		for _, item := range strings.Split(value, ",") {
			item = strings.TrimSpace(item)
			if item == "" {
				continue
			}
			name, _, _ := strings.Cut(item, ";")
			name = strings.ToLower(strings.TrimSpace(name))
			if name == "identity" || mitmDecodableCoding(name) {
				kept = append(kept, item)
			} else {
				dropped = true
			}
		}
	}
	switch {
	case !dropped:
	case len(kept) == 0:
		header.Set("Accept-Encoding", "identity")
	default:
		header.Set("Accept-Encoding", strings.Join(kept, ", "))
	}
}

// Unrecorded, so asking before the request goes out leaves no hits; a
// timed-out match counts, as narrowing is harmless.
func (x *mitmRewriteExchange) readsResponseBody() bool {
	if x == nil || x.plain {
		return false
	}
	matches := func(rule *mitmRewriteRule) bool {
		ok, err := rule.url.match(x.url)
		return ok || err != nil
	}
	for _, rule := range x.engine.responseBody.candidates(x.host) {
		if matches(rule) {
			return true
		}
	}
	for _, rule := range x.engine.responseScript.candidates(x.host) {
		if rule.script.requiresBody && matches(rule) {
			return true
		}
	}
	return false
}
