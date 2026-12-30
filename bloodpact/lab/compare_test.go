// An optional isolated comparison using the upstream Tailscale integration
// server. Both clients are in-memory test nodes on the same computer.
package bplab

import (
	"bufio"
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"net"
	"net/http/httptest"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"tailscale.com/ipn/store/mem"
	"tailscale.com/net/netns"
	"tailscale.com/tailcfg"
	"tailscale.com/tsnet"
	"tailscale.com/tstest/integration"
	"tailscale.com/tstest/integration/testcontrol"
	"tailscale.com/types/logger"
)

func servers(t *testing.T) (*tsnet.Server, *tsnet.Server, netip.Addr) {
	netns.SetEnabled(false)
	t.Cleanup(func() { netns.SetEnabled(true) })
	c := &testcontrol.Server{
		DERPMap: integration.RunDERPAndSTUN(t, logger.Discard, "127.0.0.1"),
		Logf:    logger.Discard,
	}
	c.HTTPTestServer = httptest.NewServer(c)
	t.Cleanup(c.HTTPTestServer.Close)
	ctx, cancel := context.WithTimeout(t.Context(), 20*time.Second)
	defer cancel()
	up := func(name string) (*tsnet.Server, netip.Addr) {
		s := &tsnet.Server{
			Dir: t.TempDir(), ControlURL: c.HTTPTestServer.URL, Hostname: name,
			Store: new(mem.Store), Ephemeral: true, Logf: logger.Discard, UserLogf: logger.Discard,
		}
		t.Cleanup(func() { s.Close() })
		status, err := s.Up(ctx)
		if err != nil {
			t.Fatal(err)
		}
		return s, status.TailscaleIPs[0]
	}
	a, _ := up("bp-client")
	b, ip := up("bp-peer")
	lc, err := a.LocalClient()
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 15; i++ {
		res, err := lc.Ping(ctx, ip, tailcfg.PingDisco)
		if err == nil && res.Err == "" && res.Endpoint != "" {
			t.Log("tsnet direct UDP path confirmed")
			return a, b, ip
		}
		time.Sleep(200 * time.Millisecond)
	}
	t.Fatal("tsnet direct UDP not established")
	return nil, nil, netip.Addr{}
}

type link struct {
	name     string
	down, up int
	delay    time.Duration
}

func udp(t *testing.T) net.PacketConn {
	c, err := net.ListenPacket("udp4", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	return c
}

func socket(t *testing.T, addr net.Addr) net.Conn {
	c, err := net.Dial("udp4", addr.String())
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(func() { c.Close() })
	return c
}

// Shape complete inner datagrams including UDP and IPv4. Preserve FIFO order;
// outer tunnel overhead is deliberately outside this controlled bottleneck.
func pipePackets(read func([]byte) (int, error), write func([]byte) (int, error), rate int, l link) {
	type queued struct {
		due time.Time
		b   []byte
	}
	q := make(chan queued, 1024)
	stopped := make(chan struct{})
	defer close(q)
	go func() {
		defer close(stopped)
		for pkt := range q {
			time.Sleep(time.Until(pkt.due))
			if _, err := write(pkt.b); err != nil {
				return
			}
		}
	}()

	var free, epoch time.Time
	var buf [2048]byte
	for {
		n, err := read(buf[:])
		if err != nil {
			return
		}
		now := time.Now()
		if n > 0 && buf[0] == 23 { // DTLS application data, after setup
			if epoch.IsZero() {
				epoch = now
			}
			// One controlled blackout in both directions.
			if l.name == "plane" && now.Sub(epoch) >= 2*time.Second && now.Sub(epoch) < 4400*time.Millisecond {
				continue
			}
		}
		if free.Before(now) {
			free = now
		}
		free = free.Add(time.Second * time.Duration(8*(n+28)) / time.Duration(rate))
		due := free.Add(l.delay)
		// Stall the plane downlink for 350 ms before the blackout, then
		// release the queued records in order. An ordered burst can be late
		// without containing any gaps in the sender's sequence numbers.
		if l.name == "plane" && rate == l.down && !epoch.IsZero() && now.Sub(epoch) >= time.Second {
			held := epoch.Add(1350*time.Millisecond + l.delay)
			if held.After(due) {
				due = held
			}
		}
		select {
		case q <- queued{due, bytes.Clone(buf[:n])}:
		case <-stopped:
			return
		}
	}
}

func forward(in net.PacketConn, out net.Conn, l link) {
	var peer net.Addr
	pipePackets(func(p []byte) (int, error) {
		for {
			n, addr, err := in.ReadFrom(p)
			if err != nil {
				return 0, err
			}
			if peer == nil {
				peer = addr
				go pipePackets(out.Read, func(b []byte) (int, error) { return in.WriteTo(b, addr) }, l.down, l)
			}
			if peer.String() == addr.String() {
				return n, nil
			}
		}
	}, out.Write, l.up, l)
}

// Both arms traverse the same pair of forwarders. Only the segment between
// them changes. One arm uses loopback UDP, the other uses tsnet.
func edge(t *testing.T, from net.PacketConn, to net.Conn, port net.Addr, l link) string {
	entry := udp(t)
	go forward(entry, to, l)
	go forward(from, socket(t, port), link{"raw", 1_000_000_000, 1_000_000_000, 0})
	return entry.LocalAddr().String()
}

func TestCompare(t *testing.T) {
	a, b, ip := servers(t)
	exe, err := filepath.Abs("../bloodpact")
	if err != nil {
		t.Fatal(err)
	}
	for _, l := range []link{
		{"link10", 10_000_000, 1_000_000, 5 * time.Millisecond},
		{"plane", 1_000_000, 256_000, 110 * time.Millisecond},
		{"dialup", 56_000, 33_600, 70 * time.Millisecond},
	} {
		t.Run(l.name, func(t *testing.T) {
			ctx, cancel := context.WithTimeout(t.Context(), 40*time.Second)
			defer cancel()
			key := filepath.Join(t.TempDir(), "trial.key")
			var secret [32]byte
			rand.Read(secret[:])
			if err := os.WriteFile(key, secret[:], 0600); err != nil {
				t.Fatal(err)
			}
			left, right := udp(t), udp(t)
			lh, rh := left.LocalAddr(), right.LocalAddr()
			left.Close()
			right.Close()
			serv := exec.CommandContext(ctx, exe, "serve", key, lh.String(), rh.String())
			stderr, err := serv.StderrPipe()
			if err != nil {
				t.Fatal(err)
			}
			if err := serv.Start(); err != nil {
				t.Fatal(err)
			}
			defer func() {
				if serv.ProcessState == nil {
					serv.Process.Kill()
					serv.Wait()
				}
			}()
			scanner := bufio.NewScanner(stderr)
			if !scanner.Scan() || !strings.HasPrefix(scanner.Text(), "Bloodpact ready") {
				t.Fatal("server startup", scanner.Text())
			}
			outer := udp(t)
			x := edge(t, outer, socket(t, outer.LocalAddr()), lh, l)
			receiver, err := b.ListenPacket("udp", net.JoinHostPort(ip.String(), "0"))
			if err != nil {
				t.Fatal(err)
			}
			defer receiver.Close()
			sender, err := a.Dial(ctx, "udp", receiver.LocalAddr().String())
			if err != nil {
				t.Fatal(err)
			}
			defer sender.Close()
			y := edge(t, receiver, sender, rh, l)
			args := []string{"compare", key, x, y, "--profile", l.name, "--seconds", "7"}
			if os.Getenv("BLOODPACT_REVERSE") == "1" {
				args = append(args, "--reverse")
			}
			output, err := exec.CommandContext(ctx, exe, args...).CombinedOutput()
			t.Logf("%s", output)
			if err != nil {
				t.Error(err)
			}
			if err := serv.Wait(); err != nil {
				t.Error(err)
			}
			lines := bytes.Split(bytes.TrimSpace(output), []byte("\n"))
			if len(lines) != 2 {
				t.Fatal("expected both paths")
			}
			for _, line := range lines {
				var row struct {
					Status   string
					Gap      int `json:"max_gap_us"`
					Progress int `json:"advancing_groups"`
					Late     int `json:"late_groups"`
				}
				if json.Unmarshal(line, &row) != nil || row.Status != "ok" || row.Progress == 0 {
					t.Fatal("incomplete trial")
				}
				if l.name == "plane" && (row.Gap < 2_300_000 || row.Late == 0) {
					t.Fatal("missed simulated outage or late burst")
				}
			}
			lc, err := a.LocalClient()
			if err != nil {
				t.Fatal(err)
			}
			res, err := lc.Ping(ctx, ip, tailcfg.PingDisco)
			if err != nil || res.Err != "" || res.Endpoint == "" {
				t.Fatal("lost direct UDP")
			}
		})
	}
}
