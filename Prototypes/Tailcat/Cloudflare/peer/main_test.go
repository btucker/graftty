package main

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/pem"
	"net"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/tailscale/tailcat"
	"golang.org/x/crypto/ssh"
	"tailscale.com/tailcfg"
)

// Compact Tailcat addresses normalize embedded region IDs to 1. Saving that ID
// alone turns a working parent into a nonexistent public DERP region on restart.
func TestHomeRetainsEmbeddedDERPDescriptor(t *testing.T) {
	info := &tailcat.ConnInfo{Region: []*tailcfg.DERPRegion{{RegionID: 1, Nodes: []*tailcfg.DERPNode{{Name: "fixture", HostName: "relay.example"}}}}}
	state := homeState{}
	rememberHomeRegion(&state, info)
	if state.Region == nil || state.Region.Nodes[0].HostName != "relay.example" || state.RegionID != 0 {
		t.Fatal("embedded DERP descriptor lost on parent restart")
	}
}

// Provider-supplied devices do not establish whether the peer opened a TUN.
func TestTUNDescriptorDiagnostics(t *testing.T) {
	directory := t.TempDir()
	if err := os.Symlink("/dev/null", filepath.Join(directory, "0")); err != nil {
		t.Fatal(err)
	}
	if got := tunDescriptorState(directory); got != "not-open" {
		t.Fatalf("got %q", got)
	}
	if err := os.Symlink("/dev/net/tun", filepath.Join(directory, "8")); err != nil {
		t.Fatal(err)
	}
	if got := tunDescriptorState(directory); got != "open" {
		t.Fatalf("got %q", got)
	}
	if got := tunDescriptorState(filepath.Join(directory, "missing")); got != "unknown" {
		t.Fatalf("got %q", got)
	}
}

func TestCapabilityDiagnosticsFailClosed(t *testing.T) {
	for _, tc := range []struct{ data, want string }{
		{"Name:\tpeer\nCapEff:\t0000000000000000\n", "0000000000000000"},
		{"CapEff:\t0000000000001000\n", "0000000000001000"},
		{"Name:\tpeer\n", "unknown"},
		{"CapEff:\tinvalid\n", "unknown"},
	} {
		if got := capabilitiesFromStatus([]byte(tc.data)); got != tc.want {
			t.Fatalf("got %q, want %q", got, tc.want)
		}
	}
}

func testIdentity(t *testing.T) (ssh.Signer, string) {
	t.Helper()
	_, private, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	block, err := ssh.MarshalPrivateKey(private, "prototype")
	if err != nil {
		t.Fatal(err)
	}
	signer, err := ssh.NewSignerFromKey(private)
	if err != nil {
		t.Fatal(err)
	}
	return signer, string(pem.EncodeToMemory(block))
}

// A phone-home connection must pin the parent and require the enrolled worker key.
func TestPhoneHomeAuthentication(t *testing.T) {
	parent, _ := testIdentity(t)
	worker, _ := testIdentity(t)
	stranger, _ := testIdentity(t)
	for _, tc := range []struct {
		name   string
		client ssh.Signer
		pin    ssh.PublicKey
		wantOK bool
	}{
		{"enrolled", worker, parent.PublicKey(), true},
		{"wrong parent pin", worker, stranger.PublicKey(), false},
		{"unpaired worker", stranger, parent.PublicKey(), false},
	} {
		t.Run(tc.name, func(t *testing.T) {
			listener, err := net.Listen("tcp", "127.0.0.1:0")
			if err != nil {
				t.Fatal(err)
			}
			defer listener.Close()
			serverDone := make(chan error, 1)
			go func() {
				conn, err := listener.Accept()
				if err != nil {
					serverDone <- err
					return
				}
				defer conn.Close()
				_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
				server, _, _, err := ssh.NewServerConn(conn, parentSSHConfig(parent, worker.PublicKey()))
				if server != nil {
					server.Close()
				}
				serverDone <- err
			}()
			conn, err := net.DialTimeout("tcp", listener.Addr().String(), 5*time.Second)
			if err != nil {
				t.Fatal(err)
			}
			defer conn.Close()
			_ = conn.SetDeadline(time.Now().Add(5 * time.Second))
			client, _, _, err := ssh.NewClientConn(conn, "parent", workerSSHConfig(tc.client, tc.pin))
			if client != nil {
				client.Close()
			}
			if (err == nil) != tc.wantOK {
				t.Fatalf("client success = %v, want %v", err == nil, tc.wantOK)
			}
			<-serverDone
		})
	}
}

// The parent must be able to open a channel back over a worker-initiated connection.
func TestReverseProbePreservesBytes(t *testing.T) {
	parent, _ := testIdentity(t)
	worker, _ := testIdentity(t)
	listener, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer listener.Close()
	serverDone := make(chan error, 1)
	want := bytes.Repeat([]byte("graftty-tailcat-phone-home\x00\xff"), 40000)
	go func() {
		conn, err := listener.Accept()
		if err != nil {
			serverDone <- err
			return
		}
		defer conn.Close()
		_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
		server, channels, requests, err := ssh.NewServerConn(conn, parentSSHConfig(parent, worker.PublicKey()))
		if err != nil {
			serverDone <- err
			return
		}
		defer server.Close()
		go rejectChannels(channels)
		go ssh.DiscardRequests(requests)
		serverDone <- reverseProbe(server, want)
	}()
	conn, err := net.DialTimeout("tcp", listener.Addr().String(), 5*time.Second)
	if err != nil {
		t.Fatal(err)
	}
	defer conn.Close()
	_ = conn.SetDeadline(time.Now().Add(10 * time.Second))
	client, channels, requests, err := ssh.NewClientConn(conn, "parent", workerSSHConfig(worker, parent.PublicKey()))
	if err != nil {
		t.Fatal(err)
	}
	defer client.Close()
	go ssh.DiscardRequests(requests)
	go serveProbeChannels(context.Background(), channels, func(int64) {})
	if err := <-serverDone; err != nil {
		t.Fatal(err)
	}
}

func TestParseWorkerConfigRejectsSecretsWithoutEchoingThem(t *testing.T) {
	_, private := testIdentity(t)
	parent, _ := testIdentity(t)
	base := map[string]string{
		"PARENT_TAILCAT_ADDRESS": "secret-invalid-tailcat-address",
		"PARENT_SSH_PUBLIC_KEY":  string(ssh.MarshalAuthorizedKey(parent.PublicKey())),
		"WORKER_SSH_PRIVATE_KEY": private,
	}
	_, err := parseWorkerConfig(func(k string) string { return base[k] })
	if err == nil {
		t.Fatal("invalid address accepted")
	}
	if bytes.Contains([]byte(err.Error()), []byte(base["PARENT_TAILCAT_ADDRESS"])) {
		t.Fatal("error disclosed the secret address")
	}
}

func TestIncompleteSavedIdentityStopsBeforeListening(t *testing.T) {
	dir := t.TempDir()
	if err := os.WriteFile(filepath.Join(dir, "home.json"), []byte("{}"), 0600); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	err := runHome(ctx, dir)
	if err == nil || err.Error() != "invalid saved home identity" {
		t.Fatalf("expected invalid saved identity, got %v", err)
	}
}

func TestPrivateStateReplacementKeepsPriorFileIntact(t *testing.T) {
	path := filepath.Join(t.TempDir(), "state")
	if err := writePrivateJSON(path, "first"); err != nil {
		t.Fatal(err)
	}
	old, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer old.Close()
	if err := writePrivateJSON(path, "second"); err != nil {
		t.Fatal(err)
	}
	data := make([]byte, len(`"first"`))
	if _, err := old.ReadAt(data, 0); err != nil || string(data) != `"first"` {
		t.Fatal("overwrote the previous state in place")
	}
}
