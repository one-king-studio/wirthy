// Go + Redis, one HTTP GET = one Redis GET of a 1 KiB value.
// Minimal RESP client over a connection pool - what any Go redis client
// does under the hood (persistent connections, no connect per request).
package main

import (
	"bufio"
	"fmt"
	"net"
	"net/http"
	"os"
	"strconv"
	"sync"
)

type pool struct {
	mu    sync.Mutex
	conns []*conn
	addr  string
}

type conn struct {
	c net.Conn
	r *bufio.Reader
	w *bufio.Writer
}

func (p *pool) get() (*conn, error) {
	p.mu.Lock()
	if n := len(p.conns); n > 0 {
		c := p.conns[n-1]
		p.conns = p.conns[:n-1]
		p.mu.Unlock()
		return c, nil
	}
	p.mu.Unlock()
	c, err := net.Dial("tcp", p.addr)
	if err != nil {
		return nil, err
	}
	return &conn{c: c, r: bufio.NewReader(c), w: bufio.NewWriter(c)}, nil
}

func (p *pool) put(c *conn) {
	p.mu.Lock()
	p.conns = append(p.conns, c)
	p.mu.Unlock()
}

func (c *conn) get(key string) (string, error) {
	if _, err := fmt.Fprintf(c.w, "*2\r\n$3\r\nGET\r\n$%d\r\n%s\r\n", len(key), key); err != nil {
		return "", err
	}
	if err := c.w.Flush(); err != nil {
		return "", err
	}
	line, err := c.r.ReadString('\n')
	if err != nil {
		return "", err
	}
	if len(line) == 0 || line[0] != '$' {
		return "", fmt.Errorf("bad reply: %q", line)
	}
	n, err := strconv.Atoi(line[1 : len(line)-2])
	if err != nil {
		return "", err
	}
	buf := make([]byte, n+2)
	if _, err := readFull(c.r, buf); err != nil {
		return "", err
	}
	return string(buf[:n]), nil
}

func readFull(r *bufio.Reader, buf []byte) (int, error) {
	total := 0
	for total < len(buf) {
		n, err := r.Read(buf[total:])
		if err != nil {
			return total, err
		}
		total += n
	}
	return total, nil
}

func main() {
	addr := "127.0.0.1:6399"
	if len(os.Args) > 1 {
		addr = os.Args[1]
	}
	p := &pool{addr: addr}
	body := make([]byte, 1024)
	for i := range body {
		body[i] = 'v'
	}
	http.HandleFunc("/cache", func(w http.ResponseWriter, r *http.Request) {
		c, err := p.get()
		if err != nil {
			w.WriteHeader(500)
			return
		}
		v, err := c.get("body:1024")
		if err != nil {
			c.c.Close()
			w.WriteHeader(500)
			return
		}
		p.put(c)
		w.Header().Set("Content-Type", "text/plain")
		w.Write([]byte(v))
	})
	http.HandleFunc("/health", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "text/plain")
		w.Write([]byte("ok"))
	})
	_ = body
	http.ListenAndServe("127.0.0.1:18601", nil)
}
