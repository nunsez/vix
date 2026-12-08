// Go fasthttp side of the cross-framework comparison: `/` with no middleware and
// `/plugs` with five middlewares that each set one response header.
//
//	go run ./go-fasthttp
package main

import (
	"bytes"
	"log"
	"os"

	"github.com/valyala/fasthttp"
)

func stamp(name string, next fasthttp.RequestHandler) fasthttp.RequestHandler {
	return func(ctx *fasthttp.RequestCtx) {
		ctx.Response.Header.Set(name, "1")
		next(ctx)
	}
}

func hello(ctx *fasthttp.RequestCtx) {
	ctx.SetContentType("text/plain; charset=utf-8")
	ctx.SetBodyString("Hello, World!")
}

func plugs(ctx *fasthttp.RequestCtx) {
	ctx.SetContentType("text/plain; charset=utf-8")
	ctx.SetBodyString("plugs")
}

func main() {
	addr := os.Getenv("ADDR")
	if addr == "" {
		addr = "127.0.0.1:18084"
	}
	h := fasthttp.RequestHandler(plugs)
	for _, name := range []string{"X-Plug-1", "X-Plug-2", "X-Plug-3", "X-Plug-4", "X-Plug-5"} {
		h = stamp(name, h)
	}
	handler := func(ctx *fasthttp.RequestCtx) {
		if bytes.Equal(ctx.Path(), []byte("/plugs")) {
			h(ctx)
			return
		}
		hello(ctx)
	}
	log.Fatal(fasthttp.ListenAndServe(addr, handler))
}
