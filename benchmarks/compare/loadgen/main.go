// loadgen is the client of the comparison: raw keep-alive HTTP/1.1 over loopback,
// one goroutine per connection, so the generator stays out of the way and the
// server is what saturates.
//
// With -depth 1 it is a request/response client and reports latency. With a
// larger depth it writes a batch of requests before reading the batch of
// responses, which removes the round trip from the measurement and exposes the
// server's per-request CPU cost.
//
//	go run ./loadgen -addr 127.0.0.1:18081 -path / -c 64 -d 10s
//	go run ./loadgen -addr 127.0.0.1:18081 -path / -c 8 -depth 32 -d 10s
package main

import (
	"bufio"
	"flag"
	"fmt"
	"net"
	"os"
	"sort"
	"strings"
	"sync"
	"sync/atomic"
	"time"
)

func main() {
	addr := flag.String("addr", "127.0.0.1:18081", "host:port")
	path := flag.String("path", "/", "request target")
	conns := flag.Int("c", 64, "connections")
	depth := flag.Int("depth", 1, "requests written before the responses are read")
	duration := flag.Duration("d", 10*time.Second, "measurement duration")
	warmup := flag.Duration("w", time.Second, "warmup duration")
	flag.Parse()

	request := fmt.Sprintf("GET %s HTTP/1.1\r\nHost: localhost\r\n\r\n", *path)
	block := strings.Repeat(request, *depth)

	warm(*addr, block, *conns, *depth, *warmup)

	latencies := make([][]time.Duration, *conns)
	stop := make(chan struct{})
	var count atomic.Int64
	var wg sync.WaitGroup
	start := time.Now()
	for i := 0; i < *conns; i++ {
		if *depth == 1 {
			latencies[i] = make([]time.Duration, 0, 1<<16)
		}
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			drive(*addr, block, *depth, stop, &count, &latencies[i])
		}(i)
	}
	time.Sleep(*duration)
	close(stop)
	wg.Wait()
	elapsed := time.Since(start)

	total := count.Load()
	if total == 0 {
		fmt.Fprintln(os.Stderr, "no samples: the server answered nothing")
		os.Exit(1)
	}
	fmt.Printf("requests\t%d\n", total)
	fmt.Printf("rps\t%.0f\n", float64(total)/elapsed.Seconds())
	if *depth == 1 {
		var samples []time.Duration
		for _, s := range latencies {
			samples = append(samples, s...)
		}
		if len(samples) > 0 {
			sort.Slice(samples, func(i, j int) bool { return samples[i] < samples[j] })
			fmt.Printf("p50_us\t%.1f\n", float64(samples[len(samples)/2])/float64(time.Microsecond))
			fmt.Printf("p99_us\t%.1f\n", float64(samples[len(samples)*99/100])/float64(time.Microsecond))
		}
	}
}

// warm drives the server for the warmup duration so the connections are open and
// the CPU has ramped before the measured run.
func warm(addr, block string, conns, depth int, duration time.Duration) {
	stop := make(chan struct{})
	var count atomic.Int64
	var wg sync.WaitGroup
	for i := 0; i < conns; i++ {
		wg.Add(1)
		go func() {
			defer wg.Done()
			drive(addr, block, depth, stop, &count, nil)
		}()
	}
	time.Sleep(duration)
	close(stop)
	wg.Wait()
}

// drive owns one connection: it writes a block of `depth` requests and reads the
// same number of responses until stop closes. A failed connection ends the
// goroutine; a server that dies is reported by the missing requests.
func drive(addr, block string, depth int, stop <-chan struct{}, count *atomic.Int64, samples *[]time.Duration) {
	conn, err := net.Dial("tcp", addr)
	if err != nil {
		return
	}
	defer conn.Close()
	reader := bufio.NewReaderSize(conn, 1<<16)
	head := make([]byte, 0, 4096)
	for {
		select {
		case <-stop:
			return
		default:
		}
		// A server that does not pipeline would otherwise hang the generator, so
		// one batch is bounded instead of the whole run.
		if err := conn.SetDeadline(time.Now().Add(10 * time.Second)); err != nil {
			return
		}
		start := time.Now()
		if _, err := conn.Write([]byte(block)); err != nil {
			return
		}
		for i := 0; i < depth; i++ {
			length, err := readResponse(reader, &head)
			if err != nil {
				return
			}
			if _, err := reader.Discard(length); err != nil {
				return
			}
			if samples != nil {
				*samples = append(*samples, time.Since(start))
			}
		}
		count.Add(int64(depth))
	}
}

// readResponse consumes one response head and returns its declared body length.
// A response without Content-Length is an error, because the connection could
// not be reused.
func readResponse(reader *bufio.Reader, head *[]byte) (int, error) {
	*head = (*head)[:0]
	for {
		line, err := reader.ReadSlice('\n')
		if err != nil {
			return 0, err
		}
		*head = append(*head, line...)
		if len(line) == 2 && line[0] == '\r' {
			break
		}
	}
	length := contentLength(*head)
	if length < 0 {
		return 0, fmt.Errorf("response has no Content-Length")
	}
	return length, nil
}

// contentLength parses the Content-Length header of a response head.
func contentLength(head []byte) int {
	const name = "content-length:"
	for i := 0; i+len(name) <= len(head); i++ {
		match := true
		for j := 0; j < len(name); j++ {
			c := head[i+j]
			if c >= 'A' && c <= 'Z' {
				c += 'a' - 'A'
			}
			if c != name[j] {
				match = false
				break
			}
		}
		if !match {
			continue
		}
		k := i + len(name)
		for k < len(head) && (head[k] == ' ' || head[k] == '\t') {
			k++
		}
		value := 0
		for k < len(head) && head[k] >= '0' && head[k] <= '9' {
			value = value*10 + int(head[k]-'0')
			k++
		}
		return value
	}
	return -1
}
