package preflight

import (
	"context"
	"errors"
	"net"
	"testing"
)

func TestHeader(t *testing.T) {
	d, err := ParseHeader([]byte("#!/bin/sh\n#flathead: needs-root\n#flathead: needs-host a.com\n#flathead: needs-host b.com\n#flathead: min-disk 2G /var\n#flathead: needs-init systemd\n#flathead: exclusive\necho\n#flathead: bogus\n"))
	if err != nil {
		t.Fatal(err)
	}
	if !d.NeedsRoot || !d.Exclusive || len(d.Hosts) != 2 || d.MinDisk != 2<<30 || d.MinDiskPath != "/var" || d.NeedsInit != "systemd" {
		t.Fatalf("%+v", d)
	}
	for _, bad := range []string{"#!/bin/sh\n#flathead: needs-rot\n", "#!/bin/sh\n#flathead: min-disk\n", "#!/bin/sh\n#flathead: exclusive x\n", "#!/bin/sh\n#flathead: min-disk 2X\n"} {
		if _, err := ParseHeader([]byte(bad)); err == nil {
			t.Errorf("accepted %q", bad)
		}
	}
}

type fakeNet struct{ v4, v6, c4, c6 bool }

func (f fakeNet) LookupIP(_ context.Context, n, _ string) ([]net.IP, error) {
	if (n == "ip4" && f.v4) || (n == "ip6" && f.v6) {
		return []net.IP{net.IPv4(1, 1, 1, 1)}, nil
	}
	return nil, errors.New("nx")
}
func (f fakeNet) Dial(_ context.Context, n, _ string) error {
	if (n == "tcp4" && f.c4) || (n == "tcp6" && f.c6) {
		return nil
	}
	return errors.New("refused")
}

func find(r *Report, name string) Result {
	for _, x := range r.Results {
		if x.Name == name {
			return x
		}
	}
	return Result{Name: "missing", Status: -1}
}

func TestFamilies(t *testing.T) {
	cases := []struct {
		n        fakeNet
		dns, con Status
	}{
		{fakeNet{true, true, true, true}, OK, OK},
		{fakeNet{true, false, true, false}, Warn, Warn},
		{fakeNet{false, true, false, true}, Warn, Warn},
		{fakeNet{false, false, false, false}, Fail, Fail},
		{fakeNet{true, true, true, false}, OK, Warn},
		{fakeNet{true, true, false, false}, OK, Fail},
	}
	for i, c := range cases {
		r := Run(Options{Net: c.n, Decl: Decl{Hosts: []string{"h"}}, Root: "/nonexistent", Euid: 1000})
		if g := find(r, "DNS").Status; g != c.dns {
			t.Errorf("%d dns %v", i, g)
		}
		if g := find(r, "connectivity").Status; g != c.con {
			t.Errorf("%d conn %v", i, g)
		}
	}
	// no hosts declared: connectivity skipped
	r := Run(Options{Net: fakeNet{true, true, false, false}, Root: "/nonexistent"})
	if find(r, "connectivity").Status != -1 {
		t.Error("connectivity not skipped")
	}
}

func TestForceAndRoot(t *testing.T) {
	r := Run(Options{Net: fakeNet{}, Decl: Decl{NeedsRoot: true}, Euid: 1000, Root: "/x"})
	if find(r, "privilege").Status != Fail || !r.Failed() {
		t.Fatal("needs-root not failing")
	}
	r = Run(Options{Net: fakeNet{}, Decl: Decl{NeedsRoot: true}, Euid: 1000, Root: "/x", Force: true})
	if find(r, "privilege").Status != Warn || r.Failed() {
		t.Fatal("force not downgrading")
	}
	r = Run(Options{Net: fakeNet{true, true, true, true}, Euid: 0, Root: "/x", Force: true, PayloadArch: map[string]string{"x": "s390"}})
	if find(r, "arch").Status != Fail {
		t.Fatal("arch must stay critical under --force")
	}
}
