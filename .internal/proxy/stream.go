package main

import (
	"io"
	"net/http"

	"github.com/stripe/smokescreen/pkg/smokescreen"
)

// goproxy copies forwarded response bodies without flushing. Wrap bodies of
// unknown length to flush each write as it reaches the client.
// Replacing a body with a declared length would make goproxy drop Content-Length.
func streamUnsizedResponse(_ *smokescreen.SmokescreenContext, resp *http.Response) error {
	if resp.Body != nil && resp.ContentLength < 0 {
		resp.Body = flushingBody{resp.Body}
	}
	return nil
}

// flushingBody's WriteTo makes io.Copy flush each write to the proxy's response writer.
type flushingBody struct {
	io.ReadCloser
}

func (b flushingBody) WriteTo(w io.Writer) (int64, error) {
	rw, ok := w.(http.ResponseWriter)
	if !ok {
		return io.Copy(w, b.ReadCloser)
	}
	return io.Copy(flushingWriter{rw, http.NewResponseController(rw)}, b.ReadCloser)
}

// flushingWriter flushes each write it passes on.
type flushingWriter struct {
	io.Writer
	rc *http.ResponseController
}

func (w flushingWriter) Write(p []byte) (int, error) {
	n, err := w.Writer.Write(p)
	w.rc.Flush()
	return n, err
}
