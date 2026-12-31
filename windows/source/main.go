package main

// SideGlass for Windows: finds the Mac, receives its extra screen, and shows it in a full-screen window.
// The window is Microsoft Edge (or Chrome) pointed at this program, because it already contains
// a very fast hardware video decoder.

import (
	"crypto/rand"
	_ "embed"
	"encoding/binary"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"
)

//go:embed page.html
var page []byte

type command struct {
	T      string `json:"t"`
	ID     string `json:"id"`
	Addr   string `json:"addr"`
	Code   string `json:"code"`
	Width  int    `json:"w"`
	Height int    `json:"h"`
	Frame  uint32 `json:"n"`
	On     bool   `json:"on"`
}

type target struct{ id, name, addr, code string }

type program struct {
	finder finder
	dir    string
	quit   chan struct{}

	mu     sync.Mutex
	codes  map[string]string // remembered codes, by Mac
	page   *wsConn
	link   *link
	goal   *target
	paused bool // the person pressed "Switch Mac": don't reconnect by ourselves
	w, h   int
	// reverse: the Mac is this laptop's second screen, instead of the other way round.
	reverse bool
	browser int // the window's process, for locking and hiding it
}

func (p *program) file() string { return filepath.Join(p.dir, "codes.json") }

func (p *program) save() {
	b, _ := json.Marshal(p.codes)
	os.WriteFile(p.file(), b, 0o600)
}

func (p *program) tell(v map[string]any) {
	p.mu.Lock()
	w := p.page
	p.mu.Unlock()
	if w != nil {
		b, _ := json.Marshal(v)
		w.text(b)
	}
}

func (p *program) state(s, msg string) { p.tell(map[string]any{"t": "state", "s": s, "msg": msg}) }

// ---- the page ----

func (p *program) servePage(conn *wsConn) {
	p.mu.Lock()
	if p.page != nil {
		p.page.c.Close()
	}
	p.page = conn
	p.mu.Unlock()
	defer func() {
		conn.c.Close()
		p.mu.Lock()
		if p.page == conn {
			p.page = nil
			if p.link != nil {
				p.link.c.Close()
			}
		}
		pid := p.browser
		p.mu.Unlock()
		lockWindow(pid, false) // never leave the keyboard locked behind a closed window
	}()
	for {
		b, video, err := conn.read()
		if err != nil {
			return
		}
		if video {
			p.sendVideo(b)
			continue
		}
		var c command
		if json.Unmarshal(b, &c) != nil {
			continue
		}
		p.mu.Lock()
		l := p.link
		switch c.T {
		case "ack":
			if l != nil {
				go func(n uint32) { l.send(pcAck, binary.BigEndian.AppendUint32(nil, n)) }(c.Frame)
			}
		case "key":
			if l != nil {
				go l.send(pcNeedKey, nil)
			}
		case "screen":
			p.w, p.h = c.Width, c.Height
		case "connect":
			code := cleanCode(c.Code)
			t := &target{id: c.ID, addr: c.Addr, code: code}
			if t.id == "" {
				t.id = "address:" + c.Addr
			}
			if t.code == "" {
				t.code = p.codes[t.id]
			}
			p.goal, p.paused = t, false
		case "leave":
			p.goal, p.paused, p.reverse = nil, true, false
			if l != nil {
				l.c.Close()
			}
		case "lock":
			go lockWindow(p.browser, c.On)
		case "hide":
			go hideWindow(p.browser, c.On)
		case "swap":
			p.flip()
		case "mode":
			p.reverse = c.On
		case "screens":
			go p.tell(map[string]any{"t": "screens", "n": screens()})
		case "quit":
			go p.stop()
		}
		p.mu.Unlock()
	}
}

// flip changes direction. The connection is remade at once, now the other way round.
func (p *program) flip() {
	p.reverse = !p.reverse
	if p.link != nil {
		p.link.c.Close()
	}
}

// sendVideo passes one frame of this laptop's screen to the Mac: [full picture?][number][H.264].
func (p *program) sendVideo(b []byte) {
	p.mu.Lock()
	l, reverse := p.link, p.reverse
	p.mu.Unlock()
	if l == nil || !reverse || len(b) < 7 {
		return
	}
	if b[0] == 1 {
		video, _ := patchVideo(b[5:])
		b = append(append([]byte{}, b[:5]...), video...)
	}
	if l.send(pcVideo, b) != nil {
		l.c.Close()
	}
}

// ---- the Mac ----

func (p *program) pick() *target {
	macs := p.finder.list()
	p.mu.Lock()
	for i := range macs {
		macs[i].Saved = p.codes[macs[i].ID] != ""
	}
	p.mu.Unlock()
	p.tell(map[string]any{"t": "macs", "macs": macs})
	p.mu.Lock()
	defer p.mu.Unlock()
	if p.page == nil || p.w == 0 {
		return nil
	}
	if p.goal != nil {
		for _, m := range macs { // its address may have changed
			if m.ID == p.goal.id {
				p.goal.addr = m.Addr
			}
		}
		t := *p.goal
		return &t
	}
	if p.paused {
		return nil
	}
	for _, m := range macs {
		if code := p.codes[m.ID]; code != "" {
			p.goal = &target{id: m.ID, name: m.Name, addr: m.Addr, code: code}
			t := *p.goal
			return &t
		}
	}
	return nil
}

func (p *program) run() {
	for {
		t := p.pick()
		if t == nil {
			time.Sleep(400 * time.Millisecond)
			continue
		}
		p.state("connecting", "")
		p.mu.Lock()
		reverse := p.reverse
		p.mu.Unlock()
		began, err := p.watch(t)
		p.mu.Lock()
		swapped := p.goal != nil && p.reverse != reverse
		still := p.goal != nil && p.goal.id == t.id && p.goal.code == t.code
		if errors.Is(err, errWrongCode) && still {
			p.goal, p.paused = nil, true
			delete(p.codes, t.id)
			p.save()
		}
		p.mu.Unlock()
		switch {
		case swapped:
			p.state("connecting", "Swapping…")
		case !still:
			p.state("idle", "")
		case errors.Is(err, errWrongCode):
			p.state("idle", "That code didn't match. Check it on the Mac and try again.")
		case began:
			p.state("connecting", "Lost the Mac. Reconnecting…")
		default:
			p.state("connecting", "Can't start the picture yet. Check that SideGlass is open on the Mac and has permission to record the screen.")
		}
		time.Sleep(700 * time.Millisecond)
	}
}

// watch runs one connection until it ends. began is true if the Mac accepted us.
func (p *program) watch(t *target) (began bool, err error) {
	name, _ := os.Hostname()
	p.mu.Lock()
	reverse := p.reverse
	h := hello{Name: name, Width: p.w, Height: p.h, DrawsCursor: true}
	if reverse {
		h.Mode = "reverse"
	}
	p.mu.Unlock()
	l, err := dial(net.JoinHostPort(t.addr, fmt.Sprint(port)), t.code, h)
	if err != nil {
		return false, err
	}
	defer l.c.Close()
	p.mu.Lock()
	p.link = l
	p.mu.Unlock()
	stop := make(chan struct{})
	defer func() {
		close(stop)
		p.mu.Lock()
		p.link = nil
		p.mu.Unlock()
	}()
	// The Mac answers each ping. This steady trickle stops both Wi-Fi chips from dozing between
	// movements, which would delay the first frames by up to a tenth of a second.
	go func() {
		for {
			if l.send(pcPing, nil) != nil {
				return
			}
			select {
			case <-stop:
				return
			case <-time.After(20 * time.Millisecond):
			}
		}
	}()
	defer steadyWiFi()()

	paired, codec := false, ""
	for {
		m, err := l.read(5 * time.Second)
		if err != nil {
			return began, err
		}
		if !paired { // anything readable proves the code is right
			paired = true
			p.mu.Lock()
			if p.codes[t.id] != t.code {
				p.codes[t.id] = t.code
				p.save()
			}
			p.mu.Unlock()
		}
		switch m[0] {
		case macWelcome:
			began = true
			var w map[string]any
			if json.Unmarshal(m[1:], &w) == nil {
				w["t"], w["s"] = "state", "live"
				if reverse {
					w["s"], w["screens"] = "send", screens()
				}
				p.tell(w)
			}
		case macCursor:
			if len(m) == 6 {
				p.tell(map[string]any{"t": "at", "on": m[1] == 1, "x": binary.BigEndian.Uint16(m[2:]), "y": binary.BigEndian.Uint16(m[4:])})
			}
		case macCursorImage:
			var c map[string]any
			if json.Unmarshal(m[1:], &c) == nil {
				c["t"] = "cursor"
				p.tell(c)
			}
		case macSwap:
			p.mu.Lock()
			p.flip()
			p.mu.Unlock()
		case macLeave:
			p.mu.Lock()
			p.goal, p.paused, p.reverse = nil, true, false
			p.mu.Unlock()
			return began, nil
		case macShown:
			if len(m) == 5 {
				p.tell(map[string]any{"t": "shown", "n": binary.BigEndian.Uint32(m[1:])})
			}
		case macNeedKey:
			p.tell(map[string]any{"t": "wantkey"})
		case macStats:
			var s map[string]any
			if json.Unmarshal(m[1:], &s) == nil {
				s["t"] = "stats"
				p.tell(s)
			}
		case macVideo:
			if len(m) < 7 {
				continue
			}
			head, video := m[1:6], m[6:]
			if head[0] == 1 {
				var c string
				if video, c = patchVideo(video); c != "" && c != codec {
					codec = c
					p.tell(map[string]any{"t": "config", "codec": c})
				}
			}
			p.mu.Lock()
			w := p.page
			p.mu.Unlock()
			if w == nil {
				return began, errors.New("window closed")
			}
			if err := w.write(2, head, video); err != nil {
				return began, err
			}
		}
	}
}

func (p *program) stop() {
	p.mu.Lock()
	defer p.mu.Unlock()
	select {
	case <-p.quit:
	default:
		close(p.quit)
	}
}

// exitWithWindow ends the program a few seconds after its window is closed.
func (p *program) exitWithWindow() {
	gone, limit := 0, 60 // the first start of Edge can be slow
	for ; gone < limit; time.Sleep(time.Second) {
		p.mu.Lock()
		open := p.page != nil
		p.mu.Unlock()
		if gone++; open {
			gone, limit = 0, 5
		}
	}
	p.stop()
}

// ---- starting up ----

func (p *program) handler(host, token string) http.Handler {
	mux := http.NewServeMux()
	// The random token keeps websites and other programs on this laptop out.
	mux.HandleFunc("/"+token+"/", func(w http.ResponseWriter, r *http.Request) {
		if r.Host != host {
			http.Error(w, "no", http.StatusForbidden)
			return
		}
		if strings.HasSuffix(r.URL.Path, "/ws") {
			if r.Header.Get("Origin") != "http://"+host {
				http.Error(w, "no", http.StatusForbidden)
				return
			}
			if c, err := upgrade(w, r); err == nil {
				p.servePage(c)
			}
			return
		}
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Cache-Control", "no-store")
		w.Write(page)
	})
	return mux
}

func main() {
	// Only one copy at a time.
	guard, err := net.Listen("tcp4", "127.0.0.1:47811")
	if err != nil {
		alert("SideGlass is already open.")
		return
	}
	defer guard.Close()

	base, err := os.UserConfigDir()
	if err != nil {
		base = os.TempDir()
	}
	p := &program{dir: filepath.Join(base, "SideGlass"), codes: map[string]string{}, finder: finder{macs: map[string]mac{}}, quit: make(chan struct{})}
	os.MkdirAll(p.dir, 0o700)
	if b, err := os.ReadFile(p.file()); err == nil {
		json.Unmarshal(b, &p.codes)
	}
	if p.codes == nil {
		p.codes = map[string]string{}
	}

	ln, err := net.Listen("tcp4", "127.0.0.1:0")
	if err != nil {
		alert("SideGlass could not start: " + err.Error())
		return
	}
	raw := make([]byte, 16)
	rand.Read(raw)
	host, token := ln.Addr().String(), hex.EncodeToString(raw)
	go http.Serve(ln, p.handler(host, token))
	go p.finder.run()
	go p.run()

	url := "http://" + host + "/" + token + "/"
	if os.Getenv("SIDEGLASS_NO_WINDOW") != "" { // used for testing
		fmt.Println(url)
		<-p.quit
		return
	}
	exe := browser()
	if exe == "" {
		alert("SideGlass needs Microsoft Edge or Google Chrome.")
		return
	}
	cmd := exec.Command(exe, "--app="+url, "--start-fullscreen",
		"--user-data-dir="+filepath.Join(p.dir, "window"), "--no-first-run", "--no-default-browser-check",
		"--disable-background-timer-throttling", "--disable-renderer-backgrounding",
		"--disable-backgrounding-occluded-windows", "--disable-features=Translate,CalculateNativeWinOcclusion,GetDisplayMediaRequiresUserActivation",
		// Picks the extra screen without asking. If Windows names it differently, the browser asks instead.
		"--auto-select-desktop-capture-source=Screen 2")
	if err := cmd.Start(); err != nil {
		alert("SideGlass could not open its window: " + err.Error())
		return
	}
	p.mu.Lock()
	p.browser = cmd.Process.Pid
	p.mu.Unlock()
	go p.exitWithWindow()
	<-p.quit
	time.Sleep(300 * time.Millisecond) // the page closes itself; this is for when it can't
	cmd.Process.Kill()
}
