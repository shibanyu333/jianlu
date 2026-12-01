// JianLu serves its bundled interface on a per-session loopback URL.
package main

import (
	"crypto/rand"
	"embed"
	"encoding/hex"
	"fmt"
	"io/fs"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"sync/atomic"
	"syscall"
	"time"
	"unsafe"
)

//go:embed ui
var assets embed.FS

func run() error {
	var edge string
	for _, variable := range []string{"ProgramFiles(x86)", "ProgramFiles", "LOCALAPPDATA"} {
		if root := os.Getenv(variable); filepath.IsAbs(root) {
			candidate := filepath.Join(root, "Microsoft", "Edge", "Application", "msedge.exe")
			if _, err := os.Stat(candidate); err == nil {
				edge = candidate
				break
			}
		}
	}
	if edge == "" {
		return fmt.Errorf("请安装 Microsoft Edge 后再次启动简录。")
	}
	key := make([]byte, 24)
	if _, err := rand.Read(key); err != nil {
		return err
	}
	prefix := "/" + hex.EncodeToString(key) + "/"
	listener, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		return err
	}
	defer listener.Close()
	root, err := fs.Sub(assets, "ui")
	if err != nil {
		return err
	}
	mux := http.NewServeMux()
	mux.Handle(prefix, http.StripPrefix(prefix, http.FileServer(http.FS(root))))
	mux.HandleFunc(prefix+"login-item", serveLoginItem)
	var clients atomic.Int32
	var lastSeen atomic.Int64
	lastSeen.Store(time.Now().Unix())
	mux.HandleFunc(prefix+"session", func(w http.ResponseWriter, r *http.Request) {
		clients.Add(1)
		defer func() {
			lastSeen.Store(time.Now().Unix())
			clients.Add(-1)
		}()
		w.Header().Set("Content-Type", "text/event-stream")
		fmt.Fprint(w, ": connected\n\n")
		w.(http.Flusher).Flush()
		<-r.Context().Done()
	})
	server := &http.Server{Handler: http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Host != listener.Addr().String() {
			http.NotFound(w, r)
			return
		}
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Content-Security-Policy", "default-src 'self'; style-src 'self'; media-src 'self' blob:; img-src 'self' blob:; frame-ancestors 'none'; object-src 'none'")
		mux.ServeHTTP(w, r)
	}), ReadHeaderTimeout: 5 * time.Second}
	cmd := exec.Command(edge, "--app=http://"+listener.Addr().String()+prefix)
	if err = cmd.Start(); err != nil {
		return err
	}
	go cmd.Wait()
	go func() {
		for range time.Tick(5 * time.Second) {
			if clients.Load() == 0 && time.Now().Unix()-lastSeen.Load() > 60 {
				server.Close()
				return
			}
		}
	}()
	if err = server.Serve(listener); err != http.ErrServerClosed {
		return err
	}
	return nil
}

func main() {
	if err := run(); err != nil {
		msg, _ := syscall.UTF16PtrFromString(err.Error())
		title, _ := syscall.UTF16PtrFromString("简录 JianLu")
		syscall.NewLazyDLL("user32.dll").NewProc("MessageBoxW").Call(0, uintptr(unsafe.Pointer(msg)), uintptr(unsafe.Pointer(title)), 0x10)
		os.Exit(1)
	}
}
