// Go net/http side of the cross-framework comparison: `/` with no middleware and
// `/plugs` with five middlewares that each set one response header.
//
//	go run ./go-nethttp
package main

import (
	"io"
	"log"
	"net/http"
	"os"
)

func stamp(name string, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set(name, "1")
		next.ServeHTTP(w, r)
	})
}

func hello(w http.ResponseWriter, r *http.Request) {
	io.WriteString(w, "Hello, World!")
}

func plugs(w http.ResponseWriter, r *http.Request) {
	io.WriteString(w, "plugs")
}

func main() {
	addr := os.Getenv("ADDR")
	if addr == "" {
		addr = "127.0.0.1:18083"
	}
	mux := http.NewServeMux()
	mux.HandleFunc("/", hello)
	h := http.Handler(http.HandlerFunc(plugs))
	for _, name := range []string{"X-Plug-1", "X-Plug-2", "X-Plug-3", "X-Plug-4", "X-Plug-5"} {
		h = stamp(name, h)
	}
	mux.Handle("/plugs", h)
	log.Fatal(http.ListenAndServe(addr, mux))
}
