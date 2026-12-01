package main

import (
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"os"
	"strings"
	"unicode/utf16"

	"golang.org/x/sys/windows/registry"
)

const runKey = `Software\Microsoft\Windows\CurrentVersion\Run`
const loginItemName = "JianLu"

// The portable executable can move. Compare the registered command to this
// copy so enabling it again repairs the path after a move.
func loginItem(method, command string) (bool, error) {
	switch method {
	case http.MethodPut:
		if len(utf16.Encode([]rune(command))) >= 260 {
			return false, fmt.Errorf("程序路径过长，请将简录移到路径较短的文件夹后重试。")
		}
		key, _, err := registry.CreateKey(registry.CURRENT_USER, runKey, registry.SET_VALUE)
		if err != nil {
			return false, err
		}
		defer key.Close()
		err = key.SetStringValue(loginItemName, command)
		return err == nil, err
	case http.MethodDelete:
		key, err := registry.OpenKey(registry.CURRENT_USER, runKey, registry.SET_VALUE)
		if err == nil {
			defer key.Close()
			err = key.DeleteValue(loginItemName)
		}
		if errors.Is(err, registry.ErrNotExist) {
			err = nil
		}
		return false, err
	default:
		key, err := registry.OpenKey(registry.CURRENT_USER, runKey, registry.QUERY_VALUE)
		if errors.Is(err, registry.ErrNotExist) {
			return false, nil
		}
		if err != nil {
			return false, err
		}
		defer key.Close()
		value, _, err := key.GetStringValue(loginItemName)
		if errors.Is(err, registry.ErrNotExist) {
			return false, nil
		}
		return strings.EqualFold(value, command), err
	}
}

func serveLoginItem(w http.ResponseWriter, r *http.Request) {
	w.Header().Set("Cache-Control", "no-store")
	switch r.Method {
	case http.MethodGet:
	case http.MethodPut, http.MethodDelete:
		if r.Header.Get("Origin") != "http://"+r.Host {
			http.Error(w, "无效的设置请求。", http.StatusForbidden)
			return
		}
	default:
		w.Header().Set("Allow", "GET, PUT, DELETE")
		w.WriteHeader(http.StatusMethodNotAllowed)
		return
	}
	path, err := os.Executable()
	if err == nil {
		var registered bool
		registered, err = loginItem(r.Method, `"`+path+`"`)
		if err == nil {
			w.Header().Set("Content-Type", "application/json")
			json.NewEncoder(w).Encode(registered)
			return
		}
	}
	http.Error(w, "无法访问 Windows 启动项："+err.Error(), http.StatusInternalServerError)
}
