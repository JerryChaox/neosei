package main

/*
#include <stdlib.h>
#include <stdint.h>
*/
import "C"

import (
	"context"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"time"
	"unsafe"

	"tailscale.com/ipn"
	"tailscale.com/ipn/ipnstate"
	"tailscale.com/tsnet"
)

type peerInfo struct {
	ID       string `json:"id"`
	HostName string `json:"hostName"`
	DNSName  string `json:"dnsName"`
	IP       string `json:"ip"`
	Online   bool   `json:"online"`
	SameUser bool   `json:"sameUser"`
	OS       string `json:"os"`
}

type statusPayload struct {
	State      string     `json:"state"` // Stopped, Starting, NeedsLogin, Running, Error
	AuthURL    string     `json:"authURL,omitempty"`
	SelfIP     string     `json:"selfIP,omitempty"`
	HostName   string     `json:"hostName,omitempty"`
	LoginName  string     `json:"loginName,omitempty"`
	Error      string     `json:"error,omitempty"`
	Peers      []peerInfo `json:"peers"`
}

type bridgeState struct {
	mu           sync.Mutex
	srv          *tsnet.Server
	cancel       context.CancelFunc
	state        string
	authURL      string
	lastErr      string
	selfIP       string
	hostName     string
	loginName    string
	selfUserID    int64
	hostMode      bool
	lastLoginKick time.Time
	listeners     []net.Listener
	proxies      map[uint16]net.Listener
	trustedPeers map[string]bool // remote local-proxy source addr -> same tailscale user
}

var bridge = &bridgeState{
	state:        "Stopped",
	proxies:      make(map[uint16]net.Listener),
	trustedPeers: make(map[string]bool),
}

//export neosei_ts_start
func neosei_ts_start(stateDirC *C.char, hostnameC *C.char, hostMode C.int, ctrlPort C.uint16_t, mediaPort C.uint16_t) C.int {
	stateDir := C.GoString(stateDirC)
	hostname := C.GoString(hostnameC)
	isHost := hostMode != 0

	bridge.mu.Lock()
	if bridge.srv != nil {
		bridge.mu.Unlock()
		return 0
	}
	_ = os.MkdirAll(stateDir, 0o700)
	srv := &tsnet.Server{
		Dir:      stateDir,
		Hostname: hostname,
		Logf:     func(string, ...any) {},
	}
	ctx, cancel := context.WithCancel(context.Background())
	bridge.srv = srv
	bridge.cancel = cancel
	bridge.state = "Starting"
	bridge.authURL = ""
	bridge.lastErr = ""
	bridge.hostName = hostname
	bridge.hostMode = isHost
	bridge.mu.Unlock()

	go runServer(ctx, srv, isHost, uint16(ctrlPort), uint16(mediaPort))
	return 0
}

func runServer(ctx context.Context, srv *tsnet.Server, isHost bool, ctrlPort uint16, mediaPort uint16) {
	if err := srv.Start(); err != nil {
		setErr("start failed: " + err.Error())
		return
	}
	lc, err := srv.LocalClient()
	if err != nil {
		setErr("local client failed: " + err.Error())
		return
	}

	// Watch IPN bus so Swift gets AuthURL immediately when NeedsLogin, and Running when up.
	watcher, err := lc.WatchIPNBus(ctx, ipn.NotifyInitialState|ipn.NotifyNoPrivateKeys)
	if err != nil {
		setErr("watch bus failed: " + err.Error())
		return
	}
	defer watcher.Close()

	// Kick initial status check so we never miss an AuthURL or NeedsLogin that occurred during srv.Start().
	go syncInitialStatus(ctx, srv, lc, isHost, ctrlPort, mediaPort)

	listenersStarted := false
	for {
		n, err := watcher.Next()
		if err != nil {
			if ctx.Err() != nil {
				return
			}
			time.Sleep(500 * time.Millisecond)
			continue
		}
		if n.ErrMessage != nil && *n.ErrMessage != "" {
			bridge.mu.Lock()
			bridge.lastErr = *n.ErrMessage
			bridge.mu.Unlock()
		}
		if n.BrowseToURL != nil && *n.BrowseToURL != "" {
			bridge.mu.Lock()
			bridge.authURL = *n.BrowseToURL
			bridge.state = "NeedsLogin"
			bridge.lastErr = ""
			bridge.mu.Unlock()
		}
		if n.State != nil {
			st := *n.State
			needInteractiveLogin := false
			bridge.mu.Lock()
			switch st {
			case ipn.NeedsLogin:
				bridge.state = "NeedsLogin"
				if bridge.authURL == "" && time.Since(bridge.lastLoginKick) > 4*time.Second {
					bridge.lastLoginKick = time.Now()
					needInteractiveLogin = true
				}
			case ipn.Starting:
				if bridge.authURL == "" {
					bridge.state = "Starting"
				}
			case ipn.Running:
				bridge.state = "Running"
				bridge.authURL = ""
				bridge.lastErr = ""
			case ipn.Stopped:
				bridge.state = "Stopped"
			}
			bridge.mu.Unlock()

			if needInteractiveLogin {
				go func() {
					lctx, cancel := context.WithTimeout(ctx, 10*time.Second)
					defer cancel()
					_ = lc.StartLoginInteractive(lctx)
				}()
			}

			if st == ipn.Running {
				refreshSelfIdentity(ctx, srv)
				if isHost && !listenersStarted {
					listenersStarted = true
					startHostForwarder(ctx, srv, ctrlPort, true)
					startHostForwarder(ctx, srv, mediaPort, false)
				}
			}
		}
	}
}

func syncInitialStatus(ctx context.Context, srv *tsnet.Server, lc interface {
	Status(context.Context) (*ipnstate.Status, error)
	StartLoginInteractive(context.Context) error
}, isHost bool, ctrlPort uint16, mediaPort uint16) {
	// Wait briefly for backend to settle then inspect status.
	for i := 0; i < 6; i++ {
		if ctx.Err() != nil {
			return
		}
		sctx, cancel := context.WithTimeout(ctx, 2*time.Second)
		st, err := lc.Status(sctx)
		cancel()
		if err == nil && st != nil {
			if st.AuthURL != "" {
				bridge.mu.Lock()
				bridge.authURL = st.AuthURL
				bridge.state = "NeedsLogin"
				bridge.lastErr = ""
				bridge.mu.Unlock()
				return
			}
			if st.BackendState == "Running" {
				refreshSelfIdentity(ctx, srv)
				bridge.mu.Lock()
				bridge.state = "Running"
				bridge.authURL = ""
				bridge.lastErr = ""
				bridge.mu.Unlock()
				return
			}
			if st.BackendState == "NeedsLogin" || st.BackendState == "NoState" || st.BackendState == "Starting" {
				shouldKick := false
				bridge.mu.Lock()
				if bridge.authURL == "" && time.Since(bridge.lastLoginKick) > 4*time.Second {
					bridge.lastLoginKick = time.Now()
					shouldKick = true
				}
				bridge.mu.Unlock()
				if shouldKick {
					lctx, lcancel := context.WithTimeout(ctx, 8*time.Second)
					_ = lc.StartLoginInteractive(lctx)
					lcancel()
				}
			}
		}
		select {
		case <-ctx.Done():
			return
		case <-time.After(1500 * time.Millisecond):
		}
	}
}

func refreshSelfIdentity(ctx context.Context, srv *tsnet.Server) {
	lc, err := srv.LocalClient()
	if err != nil {
		return
	}
	st, err := lc.Status(ctx)
	if err != nil || st == nil || st.Self == nil {
		return
	}
	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	if len(st.Self.TailscaleIPs) > 0 {
		for _, ip := range st.Self.TailscaleIPs {
			if ip.Is4() {
				bridge.selfIP = ip.String()
				break
			}
		}
		if bridge.selfIP == "" {
			bridge.selfIP = st.Self.TailscaleIPs[0].String()
		}
	}
	bridge.selfUserID = int64(st.Self.UserID)
	if u, ok := st.User[st.Self.UserID]; ok {
		bridge.loginName = u.LoginName
	}
}

func startHostForwarder(ctx context.Context, srv *tsnet.Server, port uint16, checkWhoIs bool) {
	ln, err := srv.Listen("tcp", fmt.Sprintf(":%d", port))
	if err != nil {
		return
	}
	bridge.mu.Lock()
	bridge.listeners = append(bridge.listeners, ln)
	bridge.mu.Unlock()

	go func() {
		defer ln.Close()
		lc, _ := srv.LocalClient()
		for {
			remoteConn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(rc net.Conn) {
				defer rc.Close()
				sameUser := false
				if checkWhoIs && lc != nil {
					wctx, cancel := context.WithTimeout(ctx, 1500*time.Millisecond)
					if who, err := lc.WhoIs(wctx, rc.RemoteAddr().String()); err == nil && who != nil && who.Node != nil {
						bridge.mu.Lock()
						sameUser = bridge.selfUserID > 0 && int64(who.Node.User) == bridge.selfUserID
						bridge.mu.Unlock()
					}
					cancel()
				}
				localConn, err := net.DialTimeout("tcp", fmt.Sprintf("127.0.0.1:%d", port), 2*time.Second)
				if err != nil {
					return
				}
				defer localConn.Close()
				if checkWhoIs && sameUser {
					localAddr := localConn.LocalAddr().String()
					bridge.mu.Lock()
					bridge.trustedPeers[localAddr] = true
					bridge.mu.Unlock()
					defer func() {
						bridge.mu.Lock()
						delete(bridge.trustedPeers, localAddr)
						bridge.mu.Unlock()
					}()
				}
				pipeBidirectional(rc, localConn)
			}(remoteConn)
		}
	}()
}

func pipeBidirectional(a, b net.Conn) {
	var wg sync.WaitGroup
	wg.Add(2)
	go func() {
		defer wg.Done()
		_, _ = io.Copy(a, b)
		if tc, ok := a.(interface{ CloseWrite() error }); ok {
			_ = tc.CloseWrite()
		}
	}()
	go func() {
		defer wg.Done()
		_, _ = io.Copy(b, a)
		if tc, ok := b.(interface{ CloseWrite() error }); ok {
			_ = tc.CloseWrite()
		}
	}()
	wg.Wait()
}

//export neosei_ts_is_trusted_local_addr
func neosei_ts_is_trusted_local_addr(addrC *C.char) C.int {
	addr := C.GoString(addrC)
	bridge.mu.Lock()
	defer bridge.mu.Unlock()
	if bridge.trustedPeers[addr] {
		return 1
	}
	return 0
}

//export neosei_ts_status_json
func neosei_ts_status_json() *C.char {
	bridge.mu.Lock()
	srv := bridge.srv
	payload := statusPayload{
		State:     bridge.state,
		AuthURL:   bridge.authURL,
		SelfIP:    bridge.selfIP,
		HostName:  bridge.hostName,
		LoginName: bridge.loginName,
		Error:     bridge.lastErr,
		Peers:     []peerInfo{},
	}
	selfUID := bridge.selfUserID
	bridge.mu.Unlock()

	if srv != nil && payload.State != "Stopped" {
		if lc, err := srv.LocalClient(); err == nil {
			ctx, cancel := context.WithTimeout(context.Background(), 1200*time.Millisecond)
			if st, err := lc.Status(ctx); err == nil && st != nil {
				if st.AuthURL != "" {
					payload.AuthURL = st.AuthURL
					if payload.State != "Running" {
						payload.State = "NeedsLogin"
					}
					bridge.mu.Lock()
					if bridge.authURL == "" {
						bridge.authURL = st.AuthURL
						if bridge.state != "Running" {
							bridge.state = "NeedsLogin"
						}
					}
					bridge.mu.Unlock()
				}
				if st.BackendState == "Running" {
					payload.State = "Running"
				} else if st.BackendState == "NeedsLogin" && payload.AuthURL == "" {
					shouldKick := false
					bridge.mu.Lock()
					if time.Since(bridge.lastLoginKick) > 5*time.Second {
						bridge.lastLoginKick = time.Now()
						shouldKick = true
					}
					bridge.mu.Unlock()
					if shouldKick {
						go func() {
							lctx, lcancel := context.WithTimeout(context.Background(), 8*time.Second)
							defer lcancel()
							_ = lc.StartLoginInteractive(lctx)
						}()
					}
				}
				if st.Self != nil {
					selfUID = int64(st.Self.UserID)
					if len(st.Self.TailscaleIPs) > 0 && payload.SelfIP == "" {
						for _, ip := range st.Self.TailscaleIPs {
							if ip.Is4() {
								payload.SelfIP = ip.String()
								break
							}
						}
					}
					if u, ok := st.User[st.Self.UserID]; ok {
						payload.LoginName = u.LoginName
					}
				}
				for _, peer := range st.Peer {
					if peer == nil {
						continue
					}
					ipStr := ""
					for _, ip := range peer.TailscaleIPs {
						if ip.Is4() {
							ipStr = ip.String()
							break
						}
					}
					if ipStr == "" && len(peer.TailscaleIPs) > 0 {
						ipStr = peer.TailscaleIPs[0].String()
					}
					if ipStr == "" {
						continue
					}
					name := strings.TrimSuffix(peer.HostName, ".")
					dns := strings.TrimSuffix(peer.DNSName, ".")
					payload.Peers = append(payload.Peers, peerInfo{
						ID:       string(peer.ID),
						HostName: name,
						DNSName:  dns,
						IP:       ipStr,
						Online:   peer.Online,
						SameUser: selfUID > 0 && int64(peer.UserID) == selfUID,
						OS:       peer.OS,
					})
				}
			}
			cancel()
		}
	}

	b, _ := json.Marshal(payload)
	return C.CString(string(b))
}

//export neosei_ts_open_proxy
func neosei_ts_open_proxy(targetIPC *C.char, targetPort C.uint16_t) C.uint16_t {
	targetIP := C.GoString(targetIPC)
	port := uint16(targetPort)

	bridge.mu.Lock()
	srv := bridge.srv
	state := bridge.state
	bridge.mu.Unlock()

	if srv == nil || state != "Running" {
		return 0
	}
	// Validate IP or hostname cleanly
	addr := fmt.Sprintf("%s:%d", targetIP, port)
	if ip, err := netip.ParseAddr(targetIP); err == nil && ip.Is6() {
		addr = fmt.Sprintf("[%s]:%d", targetIP, port)
	}

	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		return 0
	}
	localPort := uint16(ln.Addr().(*net.TCPAddr).Port)

	bridge.mu.Lock()
	bridge.proxies[localPort] = ln
	bridge.mu.Unlock()

	go func() {
		defer func() {
			ln.Close()
			bridge.mu.Lock()
			delete(bridge.proxies, localPort)
			bridge.mu.Unlock()
		}()
		for {
			localConn, err := ln.Accept()
			if err != nil {
				return
			}
			go func(lc net.Conn) {
				defer lc.Close()
				ctx, cancel := context.WithTimeout(context.Background(), 6*time.Second)
				remoteConn, err := srv.Dial(ctx, "tcp", addr)
				cancel()
				if err != nil {
					return
				}
				defer remoteConn.Close()
				pipeBidirectional(lc, remoteConn)
			}(localConn)
		}
	}()

	return C.uint16_t(localPort)
}

//export neosei_ts_close_proxy
func neosei_ts_close_proxy(localPort C.uint16_t) {
	p := uint16(localPort)
	bridge.mu.Lock()
	ln := bridge.proxies[p]
	delete(bridge.proxies, p)
	bridge.mu.Unlock()
	if ln != nil {
		_ = ln.Close()
	}
}

//export neosei_ts_login
func neosei_ts_login() {
	bridge.mu.Lock()
	srv := bridge.srv
	bridge.lastLoginKick = time.Now()
	bridge.mu.Unlock()
	if srv == nil {
		return
	}
	go func() {
		lc, err := srv.LocalClient()
		if err != nil {
			return
		}
		ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
		defer cancel()
		_ = lc.StartLoginInteractive(ctx)
	}()
}

//export neosei_ts_logout
func neosei_ts_logout(stateDirC *C.char) {
	stateDir := C.GoString(stateDirC)
	bridge.mu.Lock()
	srv := bridge.srv
	bridge.mu.Unlock()
	if srv != nil {
		if lc, err := srv.LocalClient(); err == nil {
			ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
			_ = lc.Logout(ctx)
			cancel()
		}
	}
	neosei_ts_stop()
	if stateDir != "" {
		_ = os.RemoveAll(filepath.Clean(stateDir))
	}
}

//export neosei_ts_stop
func neosei_ts_stop() {
	bridge.mu.Lock()
	srv := bridge.srv
	cancel := bridge.cancel
	listeners := bridge.listeners
	proxies := bridge.proxies
	bridge.srv = nil
	bridge.cancel = nil
	bridge.listeners = nil
	bridge.proxies = make(map[uint16]net.Listener)
	bridge.trustedPeers = make(map[string]bool)
	bridge.state = "Stopped"
	bridge.authURL = ""
	bridge.selfIP = ""
	bridge.loginName = ""
	bridge.mu.Unlock()

	if cancel != nil {
		cancel()
	}
	for _, ln := range listeners {
		_ = ln.Close()
	}
	for _, ln := range proxies {
		_ = ln.Close()
	}
	if srv != nil {
		_ = srv.Close()
	}
}

//export neosei_ts_free_string
func neosei_ts_free_string(ptr *C.char) {
	if ptr != nil {
		C.free(unsafe.Pointer(ptr))
	}
}

func setErr(msg string) {
	bridge.mu.Lock()
	bridge.state = "Error"
	bridge.lastErr = msg
	bridge.mu.Unlock()
}

func main() {}
