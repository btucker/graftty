package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/hex"
	"encoding/json"
	"encoding/pem"
	"errors"
	"flag"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"

	"github.com/tailscale/tailcat"
	"golang.org/x/crypto/ssh"
	"golang.org/x/sys/unix"
	"tailscale.com/tailcfg"
	"tailscale.com/types/key"
)

const probeChannel = "graftty-probe@tailcat-prototype"
const announceRequest = "graftty-announce@tailcat-prototype"
const maxProbeBytes = 2 << 20

var eventMu sync.Mutex
var eventFile *os.File

func event(fields map[string]any) {
	eventMu.Lock()
	defer eventMu.Unlock()
	fields["at"] = time.Now().UTC().Format(time.RFC3339Nano)
	data, err := json.Marshal(fields)
	if err != nil {
		return
	}
	data = append(data, '\n')
	_, _ = os.Stdout.Write(data)
	if eventFile != nil {
		_, _ = eventFile.Write(data)
	}
}

func main() {
	ctx, stop := signal.NotifyContext(context.Background(), syscall.SIGINT, syscall.SIGTERM)
	defer stop()
	var err error
	if len(os.Args) < 2 {
		err = errors.New("choose home or worker")
	} else {
		switch os.Args[1] {
		case "home":
			flags := flag.NewFlagSet("home", flag.ContinueOnError)
			directory := flags.String("state-dir", "", "private directory for prototype credentials")
			if err = flags.Parse(os.Args[2:]); err == nil {
				if *directory == "" {
					err = errors.New("state-dir is required")
				} else {
					err = runHome(ctx, *directory)
				}
			}
		case "worker":
			err = runWorker(ctx)
		default:
			err = errors.New("choose home or worker")
		}
	}
	if err != nil {
		// Library errors can contain secret Tailcat addresses. Emit our stage only.
		event(map[string]any{"event": "failed", "stage": err.Error()})
		os.Exit(1)
	}
}

func parentSSHConfig(host ssh.Signer, worker ssh.PublicKey) *ssh.ServerConfig {
	config := &ssh.ServerConfig{
		PublicKeyCallback: func(metadata ssh.ConnMetadata, presented ssh.PublicKey) (*ssh.Permissions, error) {
			if metadata.User() != "graftty-prototype" || subtle.ConstantTimeCompare(presented.Marshal(), worker.Marshal()) != 1 {
				return nil, errors.New("worker is not enrolled")
			}
			return nil, nil
		},
		MaxAuthTries: 1,
	}
	config.AddHostKey(host)
	return config
}

func workerSSHConfig(worker ssh.Signer, parent ssh.PublicKey) *ssh.ClientConfig {
	return &ssh.ClientConfig{
		User:            "graftty-prototype",
		Auth:            []ssh.AuthMethod{ssh.PublicKeys(worker)},
		HostKeyCallback: ssh.FixedHostKey(parent),
		Timeout:         15 * time.Second,
	}
}

func rejectChannels(channels <-chan ssh.NewChannel) {
	for channel := range channels {
		_ = channel.Reject(ssh.Prohibited, "unsupported channel")
	}
}

func reverseProbe(connection ssh.Conn, payload []byte) error {
	channel, requests, err := connection.OpenChannel(probeChannel, nil)
	if err != nil {
		return errors.New("open reverse channel")
	}
	defer channel.Close()
	go ssh.DiscardRequests(requests)
	writeDone := make(chan error, 1)
	go func() {
		_, err := io.Copy(channel, bytes.NewReader(payload))
		if err == nil {
			err = channel.CloseWrite()
		}
		writeDone <- err
	}()
	got, err := io.ReadAll(io.LimitReader(channel, int64(len(payload)+1)))
	if err != nil {
		return errors.New("read reverse channel")
	}
	if err := <-writeDone; err != nil {
		return errors.New("write reverse channel")
	}
	if !bytes.Equal(got, payload) {
		return errors.New("reverse channel byte mismatch")
	}
	return nil
}

func serveProbeChannels(ctx context.Context, channels <-chan ssh.NewChannel, echoed func(int64)) {
	for {
		select {
		case <-ctx.Done():
			return
		case request, ok := <-channels:
			if !ok {
				return
			}
			if request.ChannelType() != probeChannel {
				_ = request.Reject(ssh.Prohibited, "unsupported channel")
				continue
			}
			channel, requests, err := request.Accept()
			if err != nil {
				return
			}
			go ssh.DiscardRequests(requests)
			n, err := io.Copy(channel, io.LimitReader(channel, maxProbeBytes))
			_ = channel.Close()
			if err != nil {
				return
			}
			echoed(n)
		}
	}
}

type workerConfig struct {
	address  tailcat.Addr
	identity ssh.Signer
	parent   ssh.PublicKey
}

func parseWorkerConfig(getenv func(string) string) (workerConfig, error) {
	var result workerConfig
	result.address = tailcat.Addr(getenv("PARENT_TAILCAT_ADDRESS"))
	if _, err := tailcat.ParseAddr(result.address); err != nil {
		return result, errors.New("invalid parent address")
	}
	var err error
	result.identity, err = ssh.ParsePrivateKey([]byte(getenv("WORKER_SSH_PRIVATE_KEY")))
	if err != nil {
		return result, errors.New("invalid worker identity")
	}
	var options []string
	var rest []byte
	result.parent, _, options, rest, err = ssh.ParseAuthorizedKey([]byte(getenv("PARENT_SSH_PUBLIC_KEY")))
	if err != nil || len(options) != 0 || len(bytes.TrimSpace(rest)) != 0 {
		return result, errors.New("invalid parent pin")
	}
	return result, nil
}

type announcement struct {
	BootID  string `json:"boot_id"`
	Runtime string `json:"runtime"`
	UID     int    `json:"uid"`
	HasTUN  bool   `json:"has_tun"`
}

type workerStatus struct {
	sync.Mutex
	Identity              announcement `json:"identity"`
	Connected             bool         `json:"connected"`
	Attempts              uint64       `json:"attempts"`
	Probes                uint64       `json:"probes"`
	Bytes                 int64        `json:"bytes"`
	Route                 string       `json:"route"`
	RelayRegion           int          `json:"relay_region"`
	RelayForced           bool         `json:"relay_forced"`
	LastStage             string       `json:"last_stage"`
	LastProbe             time.Time    `json:"last_probe"`
	ConnectMS             float64      `json:"connect_ms"`
	TUNDescriptor         string       `json:"tun_descriptor"`
	EffectiveCapabilities string       `json:"effective_capabilities"`
}

func tunDescriptorState(directory string) string {
	entries, err := os.ReadDir(directory)
	if err != nil {
		return "unknown"
	}
	for _, entry := range entries {
		target, err := os.Readlink(filepath.Join(directory, entry.Name()))
		if os.IsNotExist(err) {
			continue
		} // Another goroutine may have closed the descriptor.
		if err != nil {
			return "unknown"
		}
		target = strings.TrimSuffix(target, " (deleted)")
		if target == "/dev/net/tun" || target == "anon_inode:[tun]" {
			return "open"
		}
	}
	return "not-open"
}

func capabilitiesFromStatus(data []byte) string {
	for _, line := range strings.Split(string(data), "\n") {
		if value, ok := strings.CutPrefix(line, "CapEff:"); ok {
			value = strings.TrimSpace(value)
			if _, err := strconv.ParseUint(value, 16, 64); err == nil {
				return value
			}
		}
	}
	return "unknown"
}

func runWorker(ctx context.Context) error {
	if err := constrainWorkerPrivileges(); err != nil {
		return err
	}
	config, err := parseWorkerConfig(os.Getenv)
	if err != nil {
		return err
	}
	maximum := 900
	if value, err := strconv.Atoi(os.Getenv("POC_MAX_SECONDS")); err == nil && value > 0 && value <= 900 {
		maximum = value
	}
	ctx, cancel := context.WithTimeout(ctx, time.Duration(maximum)*time.Second)
	defer cancel()
	_, tunError := os.Stat("/dev/net/tun")
	status := &workerStatus{
		Identity:    announcement{BootID: randomHex(16), Runtime: runtime.GOOS + "/" + runtime.GOARCH, UID: os.Getuid(), HasTUN: tunError == nil},
		RelayForced: os.Getenv("TS_DEBUG_ALWAYS_USE_DERP") == "true",
	}
	mux := http.NewServeMux()
	mux.HandleFunc("GET /status", func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.Header().Set("Cache-Control", "no-store")
		status.Lock()
		defer status.Unlock()
		status.TUNDescriptor = tunDescriptorState("/proc/self/fd")
		data, err := os.ReadFile("/proc/self/status")
		status.EffectiveCapabilities = "unknown"
		if err == nil {
			status.EffectiveCapabilities = capabilitiesFromStatus(data)
		}
		_ = json.NewEncoder(w).Encode(status)
	})
	server := &http.Server{Addr: ":8080", Handler: mux, ReadHeaderTimeout: 3 * time.Second, WriteTimeout: 3 * time.Second, MaxHeaderBytes: 8192}
	go func() {
		defer server.Close()
		for ctx.Err() == nil {
			workerAttempt(ctx, config, status)
			select {
			case <-ctx.Done():
				return
			case <-time.After(2 * time.Second):
			}
		}
	}()
	event(map[string]any{"event": "worker-started", "boot_id": status.Identity.BootID, "uid": status.Identity.UID, "has_tun": status.Identity.HasTUN})
	if err := server.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
		return errors.New("status server failed")
	}
	return nil
}

func workerAttempt(ctx context.Context, config workerConfig, status *workerStatus) {
	started := time.Now()
	status.Lock()
	status.Attempts++
	status.LastStage = "dial"
	status.Connected = false
	status.Unlock()
	peer := &tailcat.Client{Server: config.address, Logf: func(string, ...any) {}}
	defer peer.Close()
	dialCtx, cancel := context.WithTimeout(ctx, 20*time.Second)
	connection, err := peer.DialTCPPort(dialCtx, 8801)
	cancel()
	if err != nil {
		return
	}
	defer connection.Close()
	stopClose := context.AfterFunc(ctx, func() { _ = connection.Close() })
	defer stopClose()
	_ = connection.SetDeadline(time.Now().Add(15 * time.Second))
	status.Lock()
	status.LastStage = "ssh"
	status.Unlock()
	client, channels, requests, err := ssh.NewClientConn(connection, "parent", workerSSHConfig(config.identity, config.parent))
	if err != nil {
		return
	}
	defer client.Close()
	go ssh.DiscardRequests(requests)
	info, _ := json.Marshal(status.Identity)
	ok, _, err := client.SendRequest(announceRequest, true, info)
	if err != nil || !ok {
		return
	}
	_ = connection.SetDeadline(time.Time{})
	status.Lock()
	status.Connected = true
	status.ConnectMS = float64(time.Since(started).Microseconds()) / 1000
	status.LastStage = "connected"
	status.LastProbe = time.Now()
	status.Unlock()
	event(map[string]any{"event": "phone-home-connected", "boot_id": status.Identity.BootID})
	monitorCtx, stopMonitor := context.WithCancel(ctx)
	defer stopMonitor()
	go func() {
		ticker := time.NewTicker(5 * time.Second)
		defer ticker.Stop()
		for {
			pingCtx, cancel := context.WithTimeout(monitorCtx, 2*time.Second)
			path, err := peer.DiscoPing(pingCtx)
			cancel()
			status.Lock()
			if err == nil {
				status.Route = "relay"
				if path.Endpoint != "" {
					status.Route = "direct"
				}
				status.RelayRegion = int(path.DERPRegionID)
			}
			stalled := time.Since(status.LastProbe) > 20*time.Second
			status.Unlock()
			if stalled {
				_ = connection.Close()
				return
			}
			select {
			case <-monitorCtx.Done():
				return
			case <-ticker.C:
			}
		}
	}()
	serveProbeChannels(ctx, channels, func(n int64) {
		status.Lock()
		status.Probes++
		status.Bytes += n
		status.LastProbe = time.Now()
		status.Unlock()
	})
	status.Lock()
	status.Connected = false
	status.LastStage = "disconnected"
	status.Unlock()
}

type homeState struct {
	Node     key.NodePrivate      `json:"node"`
	PSK      tailcat.PresharedKey `json:"psk"`
	RegionID tailcfg.DERPRegionID `json:"region_id"`
	Region   *tailcfg.DERPRegion  `json:"region,omitempty"`
}

func rememberHomeRegion(state *homeState, info *tailcat.ConnInfo) {
	state.RegionID = info.RegionID
	state.Region = nil
	if len(info.Region) > 0 {
		state.Region = info.Region[0]
		state.RegionID = 0
	}
}

func runHome(ctx context.Context, directory string) error {
	if err := os.MkdirAll(directory, 0700); err != nil {
		return errors.New("private directory unavailable")
	}
	if err := os.Chmod(directory, 0700); err != nil {
		return errors.New("private directory permissions")
	}
	// A second parent must not publish conflicting bootstrap keys to this directory.
	stateDirectory, err := os.Open(directory)
	if err != nil {
		return errors.New("private directory unavailable")
	}
	defer stateDirectory.Close()
	if err := unix.Flock(int(stateDirectory.Fd()), unix.LOCK_EX|unix.LOCK_NB); err != nil {
		return errors.New("cannot lock the private directory for this parent")
	}
	logFile, err := os.OpenFile(filepath.Join(directory, "events.jsonl"), os.O_APPEND|os.O_CREATE|os.O_WRONLY, 0600)
	if err != nil {
		return errors.New("private event log unavailable")
	}
	eventMu.Lock()
	eventFile = logFile
	eventMu.Unlock()
	defer func() { eventMu.Lock(); eventFile = nil; _ = logFile.Close(); eventMu.Unlock() }()
	host, _, err := identityFile(filepath.Join(directory, "parent.key"))
	if err != nil {
		return err
	}
	worker, workerPrivate, err := identityFile(filepath.Join(directory, "worker.key"))
	if err != nil {
		return err
	}
	statePath := filepath.Join(directory, "home.json")
	var state homeState
	if existing, err := os.ReadFile(statePath); err == nil {
		if err := json.Unmarshal(existing, &state); err != nil || state.Node.IsZero() || state.PSK.IsZero() {
			return errors.New("invalid saved home identity")
		}
	} else if os.IsNotExist(err) {
		state = homeState{Node: key.NewNode(), PSK: tailcat.NewPresharedKey()}
	} else {
		return errors.New("home identity unavailable")
	}
	// Legacy prototype state stored an ID from a compact address without its
	// descriptor. Auto-detect once rather than treating that local ID as public.
	if state.Region == nil {
		state.RegionID = 0
	}
	peer := &tailcat.Server{Key: state.Node, PresharedKey: state.PSK, RegionID: state.RegionID, Region: state.Region, Logf: func(string, ...any) {}}
	defer peer.Close()
	startupCtx, cancel := context.WithTimeout(ctx, 30*time.Second)
	listener, err := peer.Listen(startupCtx, "tcp", ":8801")
	cancel()
	if err != nil {
		return errors.New("tailcat home startup failed")
	}
	defer listener.Close()
	info, err := tailcat.ParseAddr(peer.TailcatAddr())
	if err != nil {
		return errors.New("parent address generation failed")
	}
	rememberHomeRegion(&state, &info)
	if err := writePrivateJSON(statePath, state); err != nil {
		return err
	}
	controlPath := filepath.Join(directory, "control-token")
	token, err := os.ReadFile(controlPath)
	if os.IsNotExist(err) {
		token = []byte(randomHex(32))
		err = replacePrivateFile(controlPath, token)
	}
	if err != nil {
		return errors.New("control token unavailable")
	}
	secrets := map[string]string{
		"CONTROL_TOKEN":          string(token),
		"PARENT_TAILCAT_ADDRESS": string(peer.TailcatAddr()),
		"PARENT_SSH_PUBLIC_KEY":  strings.TrimSpace(string(ssh.MarshalAuthorizedKey(host.PublicKey()))),
		"WORKER_SSH_PRIVATE_KEY": workerPrivate,
	}
	if err := writePrivateJSON(filepath.Join(directory, "secrets.json"), secrets); err != nil {
		return err
	}
	stopListener := context.AfterFunc(ctx, func() { _ = listener.Close() })
	defer stopListener()
	event(map[string]any{"event": "home-ready", "ssh_pin": ssh.FingerprintSHA256(host.PublicKey())})
	for {
		connection, err := listener.Accept()
		if err != nil {
			if ctx.Err() != nil {
				return nil
			}
			return errors.New("parent accept failed")
		}
		go homeConnection(ctx, connection, parentSSHConfig(host, worker.PublicKey()))
	}
}

func homeConnection(ctx context.Context, connection net.Conn, config *ssh.ServerConfig) {
	defer connection.Close()
	stopClose := context.AfterFunc(ctx, func() { _ = connection.Close() })
	defer stopClose()
	_ = connection.SetDeadline(time.Now().Add(15 * time.Second))
	server, channels, requests, err := ssh.NewServerConn(connection, config)
	if err != nil {
		event(map[string]any{"event": "ssh-rejected"})
		return
	}
	defer server.Close()
	go rejectChannels(channels)
	var hello announcement
	request, ok := <-requests
	if !ok {
		return
	}
	if request.Type != announceRequest || len(request.Payload) > 4096 || json.Unmarshal(request.Payload, &hello) != nil || len(hello.BootID) != 32 {
		_ = request.Reply(false, nil)
		return
	}
	if _, err := hex.DecodeString(hello.BootID); err != nil {
		_ = request.Reply(false, nil)
		return
	}
	if err := request.Reply(true, nil); err != nil {
		return
	}
	go ssh.DiscardRequests(requests)
	for sequence := 1; ctx.Err() == nil; sequence++ {
		length := 256
		if sequence == 1 {
			length = 1 << 20
		}
		payload := make([]byte, length)
		if _, err := rand.Read(payload); err != nil {
			return
		}
		_ = connection.SetDeadline(time.Now().Add(20 * time.Second))
		started := time.Now()
		if err := reverseProbe(server, payload); err != nil {
			event(map[string]any{"event": "phone-home-disconnected", "boot_id": hello.BootID})
			return
		}
		digest := sha256.Sum256(payload)
		event(map[string]any{"event": "verified", "boot_id": hello.BootID, "probe": sequence, "bytes": length, "sha256": hex.EncodeToString(digest[:]), "ms": float64(time.Since(started).Microseconds()) / 1000, "uid": hello.UID, "has_tun": hello.HasTUN, "runtime": hello.Runtime})
		select {
		case <-ctx.Done():
			return
		case <-time.After(5 * time.Second):
		}
	}
}

func identityFile(path string) (ssh.Signer, string, error) {
	data, err := os.ReadFile(path)
	if os.IsNotExist(err) {
		_, private, err := ed25519.GenerateKey(rand.Reader)
		if err != nil {
			return nil, "", errors.New("identity generation failed")
		}
		block, err := ssh.MarshalPrivateKey(private, "graftty prototype")
		if err != nil {
			return nil, "", errors.New("identity encoding failed")
		}
		data = pem.EncodeToMemory(block)
		if err := replacePrivateFile(path, data); err != nil {
			return nil, "", errors.New("identity storage failed")
		}
	} else if err != nil {
		return nil, "", errors.New("identity unavailable")
	}
	identity, err := ssh.ParsePrivateKey(data)
	if err != nil {
		return nil, "", errors.New("identity invalid")
	}
	return identity, string(data), nil
}

func writePrivateJSON(path string, value any) error {
	data, err := json.MarshalIndent(value, "", "  ")
	if err != nil {
		return errors.New("private state encoding failed")
	}
	return replacePrivateFile(path, data)
}

func replacePrivateFile(path string, data []byte) error {
	temp, err := os.CreateTemp(filepath.Dir(path), ".pending-*")
	if err != nil {
		return errors.New("private state creation failed")
	}
	defer os.Remove(temp.Name())
	if _, err = temp.Write(data); err == nil {
		err = temp.Sync()
	}
	closeErr := temp.Close()
	if err != nil || closeErr != nil || os.Rename(temp.Name(), path) != nil {
		return errors.New("private state storage failed")
	}
	return nil
}

func randomHex(length int) string {
	data := make([]byte, length)
	if _, err := rand.Read(data); err != nil {
		panic(fmt.Errorf("random source unavailable"))
	}
	return hex.EncodeToString(data)
}
