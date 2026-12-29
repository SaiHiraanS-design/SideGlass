package main

// Finds Macs running SideGlass on the same network.

import (
	"net"
	"sort"
	"strings"
	"sync"
	"time"
)

type mac struct {
	ID   string `json:"id"`
	Name string `json:"name"`
	Addr string `json:"addr"`
	// Saved means the code was typed before, so it isn't needed again.
	Saved bool `json:"saved"`
	seen  time.Time
}

type finder struct {
	mu   sync.Mutex
	macs map[string]mac
}

func (f *finder) list() []mac {
	f.mu.Lock()
	defer f.mu.Unlock()
	out := []mac{}
	for id, m := range f.macs {
		if time.Since(m.seen) > 6*time.Second {
			delete(f.macs, id)
			continue
		}
		out = append(out, m)
	}
	sort.Slice(out, func(i, j int) bool { return out[i].Name < out[j].Name })
	return out
}

func broadcasts() []net.IP {
	out := []net.IP{net.IPv4bcast}
	addrs, _ := net.InterfaceAddrs()
	for _, a := range addrs {
		n, ok := a.(*net.IPNet)
		if !ok || n.IP.To4() == nil {
			continue
		}
		if n.IP.IsLoopback() {
			out = append(out, n.IP)
			continue
		}
		ip, m := n.IP.To4(), net.IP(n.Mask).To4()
		if m == nil {
			continue
		}
		b := make(net.IP, 4)
		for i := range b {
			b[i] = ip[i] | ^m[i]
		}
		out = append(out, b)
	}
	return out
}

func (f *finder) run() {
	f.macs = map[string]mac{}
	for {
		if c, err := net.ListenUDP("udp4", nil); err == nil {
			f.search(c)
			c.Close()
		}
		time.Sleep(time.Second)
	}
}

func (f *finder) search(c *net.UDPConn) {
	done := make(chan struct{})
	defer close(done)
	go func() {
		for {
			for _, ip := range broadcasts() { // re-read each time: Wi-Fi can change
				c.WriteToUDP([]byte("SIDEGLASS?1"), &net.UDPAddr{IP: ip, Port: port})
			}
			select {
			case <-done:
				return
			case <-time.After(1500 * time.Millisecond):
			}
		}
	}()
	buf := make([]byte, 1024)
	errs := 0
	for {
		n, from, err := c.ReadFromUDP(buf)
		if err != nil {
			// Windows reports "nobody answered" here; only give up if it keeps failing.
			if errs++; errs > 50 {
				return
			}
			time.Sleep(20 * time.Millisecond)
			continue
		}
		errs = 0
		p := strings.SplitN(string(buf[:n]), "\n", 4)
		if len(p) < 4 || p[0] != "SIDEGLASS!1" || len(p[1]) > 64 {
			continue
		}
		f.mu.Lock()
		if len(f.macs) < 50 {
			f.macs[p[1]] = mac{ID: p[1], Name: p[2], Addr: from.IP.String(), seen: time.Now()}
		}
		f.mu.Unlock()
	}
}
