// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"crypto/tls"
	"encoding/base64"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"time"

	"gopkg.in/yaml.v3"

	"github.com/snowops-oss/snowopslabs/internal/tlscert"
)

// serveTeamAPI starts a cluster API whose certificate names "kubernetes", as
// k3d's does, and writes the lab's admin kubeconfig for it.
func (l *terminal) serveTeamAPI() {
	l.t.Helper()
	pair, err := tlscert.Ensure(l.t.TempDir(), []string{"kubernetes"}, time.Now())
	if err != nil {
		l.t.Fatal(err)
	}
	cert, err := tls.LoadX509KeyPair(pair.CertFile, pair.KeyFile)
	if err != nil {
		l.t.Fatal(err)
	}
	ca, err := os.ReadFile(pair.CertFile)
	if err != nil {
		l.t.Fatal(err)
	}
	srv := httptest.NewUnstartedServer(http.NotFoundHandler())
	srv.TLS = &tls.Config{Certificates: []tls.Certificate{cert}, MinVersion: tls.VersionTLS12}
	srv.StartTLS()
	l.t.Cleanup(srv.Close)
	dir := filepath.Join(l.Home, "state", "clitest")
	if err := os.MkdirAll(dir, 0o750); err != nil {
		l.t.Fatal(err)
	}
	src := labKubeconfig(srv.URL, base64.StdEncoding.EncodeToString(ca))
	if err := os.WriteFile(filepath.Join(dir, "kubeconfig"), []byte(src), 0o600); err != nil {
		l.t.Fatal(err)
	}
}

// participantCluster answers the calls `users kubeconfig` makes. The
// namespaces in deployed exist; created says every object is already there.
func (l *terminal) participantCluster(deployed string, created bool) {
	l.t.Helper()
	already := ""
	if created {
		already = `echo 'error: failed to create: "x" already exists' >&2; exit 1`
	}
	l.Stub(l.t, "kubectl", `#!/bin/sh
printf '%s\t%s\n' kubectl "$*" >>"$STUB_LOG"
case "$*" in
  *"create token"*) echo participant-token ;;
  *"create serviceaccount"* | *"create rolebinding"*) `+already+`;;
  "get namespace "*)
    for ns in `+deployed+`; do
      [ "$*" != "get namespace $ns --no-headers" ] || { echo "$ns Active 1h"; exit 0; }
    done
    exit 1
    ;;
esac
exit 0
`)
}

func TestUsersKubeconfig_GivesAParticipantTheirOwnToken(t *testing.T) {
	for _, created := range []bool{false, true} {
		l := newTerminal(t)
		l.serveTeamAPI()
		l.participantCluster("demo-app monitoring", created)
		l.mustRun("users", "add", "pat", "--role", "participant", "--password", "pw")

		r := l.mustRun("users", "kubeconfig", "pat", "--address", "127.0.0.1", "--duration", "4h")
		var doc struct {
			Clusters []struct {
				Cluster struct {
					Server        string `yaml:"server"`
					TLSServerName string `yaml:"tls-server-name"`
				} `yaml:"cluster"`
			} `yaml:"clusters"`
			Contexts []struct {
				Context struct {
					User string `yaml:"user"`
				} `yaml:"context"`
			} `yaml:"contexts"`
			Users []struct {
				Name string            `yaml:"name"`
				User map[string]string `yaml:"user"`
			} `yaml:"users"`
		}
		if err := yaml.Unmarshal([]byte(r.stdout), &doc); err != nil {
			t.Fatalf("stdout is not a kubeconfig: %v\n%s", err, r.stdout)
		}
		if len(doc.Users) != 1 || doc.Users[0].Name != "participant-pat" || len(doc.Users[0].User) != 1 || doc.Users[0].User["token"] != "participant-token" {
			t.Errorf("users %+v, want only participant-pat with its token", doc.Users)
		}
		if doc.Contexts[0].Context.User != "participant-pat" {
			t.Errorf("the context uses %q, want participant-pat", doc.Contexts[0].Context.User)
		}
		if strings.Contains(r.stdout, "client-key-data") {
			t.Errorf("the admin's key is in a participant's kubeconfig:\n%s", r.stdout)
		}
		if c := doc.Clusters[0].Cluster; !strings.HasPrefix(c.Server, "https://127.0.0.1:") || c.TLSServerName != "kubernetes" {
			t.Errorf("cluster %+v, want the given address checked against kubernetes", c)
		}
		if !strings.Contains(r.stderr, `"pat" can change demo-app and read the rest of the cluster, for 4h0m0s`) {
			t.Errorf("stderr does not say what the file reaches:\n%s", r.stderr)
		}
		calls := l.Calls(t)
		for _, want := range []string{
			"kubectl apply -f " + filepath.Join(l.Root, participantManifest),
			"kubectl -n demo-app create rolebinding lab-participants --clusterrole=lab-participant-app --group=system:serviceaccounts:lab-participants",
			"kubectl -n monitoring create rolebinding lab-participants --clusterrole=lab-participant-dashboards --group=system:serviceaccounts:lab-participants",
			"kubectl -n lab-participants create serviceaccount participant-pat",
			"kubectl -n lab-participants create token participant-pat --duration=4h0m0s",
		} {
			if !slices.Contains(calls, want) {
				t.Errorf("no call %q in:\n%s", want, strings.Join(calls, "\n"))
			}
		}
	}
}

func TestUsersKubeconfig_WarnsWhenNoAppIsDeployed(t *testing.T) {
	l := newTerminal(t)
	l.serveTeamAPI()
	l.participantCluster("default", false)
	l.mustRun("users", "add", "pat", "--role", "participant", "--password", "pw")
	r := l.mustRun("users", "kubeconfig", "pat", "--address", "127.0.0.1")
	if !strings.Contains(r.stderr, "Warning: no app is deployed") {
		t.Errorf("stderr does not warn that the file can only read:\n%s", r.stderr)
	}
}

func TestUsersKubeconfig_Failures(t *testing.T) {
	tests := []struct {
		name, fails string
		args        []string
		wantErr     string
	}{
		{"a user that does not exist", "", []string{"ghost"}, `user "ghost" not found`},
		{"an operator", "", []string{"olive"}, "labctl ui kubeconfig"},
		{"a name Kubernetes refuses", "", []string{"Pat Lee"}, "lower-case letters"},
		{"a token shorter than Kubernetes issues", "", []string{"pat", "--duration", "5m"}, "10m0s or longer"},
		{"an address of another machine", "", []string{"pat", "--address", "192.0.2.1"}, "not one of this machine's addresses"},
		{"the roles cannot be applied", "apply", []string{"pat"}, "giving participants access"},
		{"the binding cannot be made", "create rolebinding", []string{"pat"}, "giving participants access"},
		{"the ServiceAccount cannot be made", "create serviceaccount", []string{"pat"}, "creating the ServiceAccount"},
		{"no token", "create token", []string{"pat"}, "issuing a token"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			l := newTerminal(t)
			l.serveTeamAPI()
			l.mustRun("users", "add", "olive", "--role", "operator", "--password", "pw")
			l.mustRun("users", "add", "pat", "--role", "participant", "--password", "pw")
			l.mustRun("users", "add", "Pat Lee", "--role", "participant", "--password", "pw")
			if tt.fails != "" {
				l.Stub(t, "kubectl", "#!/bin/sh\ncase \"$*\" in *\""+tt.fails+"\"*) echo 'error: forbidden' >&2; exit 1 ;; esac\necho ok\n")
			}
			args := append([]string{"users", "kubeconfig"}, tt.args...)
			if !slices.Contains(args, "--address") {
				args = append(args, "--address", "127.0.0.1")
			}
			r := l.run(args...)
			if r.exitCode() != 1 || !strings.Contains(r.stderr, tt.wantErr) {
				t.Errorf("exit %d, stderr %q; want exit 1 saying %q", r.exitCode(), r.stderr, tt.wantErr)
			}
			if r.stdout != "" {
				t.Errorf("a refused command wrote a kubeconfig:\n%s", r.stdout)
			}
		})
	}
}

func TestWithToken_RefusesAFileItCannotRewrite(t *testing.T) {
	good := labKubeconfig("https://127.0.0.1:6443", "Y2E=")
	tests := []struct{ name, src, token, wantErr string }{
		{"no token", good, "", "empty token"},
		{"not YAML", "contexts: [", "tok", "reading the lab's kubeconfig"},
		{"no context", "contexts: []\n", "tok", "holds 0 contexts"},
		{"a context with no settings", "contexts:\n- name: a\n", "tok", "no settings"},
	}
	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			if _, err := withToken([]byte(tt.src), "participant-pat", tt.token); err == nil || !strings.Contains(err.Error(), tt.wantErr) {
				t.Errorf("error %v, want one containing %q", err, tt.wantErr)
			}
		})
	}
}

func TestUsers_RemoveRevokesTheKubeconfig(t *testing.T) {
	const revoke = "-n lab-participants delete serviceaccount participant-pat --ignore-not-found"
	add := func(t *testing.T, name string) *terminal {
		t.Helper()
		l := newTerminal(t)
		l.mustRun("users", "add", name, "--role", "participant", "--password", "pw")
		return l
	}
	t.Run("a participant with a kubeconfig", func(t *testing.T) {
		l := add(t, "pat")
		l.Stub(t, "kubectl", "#!/bin/sh\ncase \"$*\" in \""+revoke+"\"*) echo serviceaccount/participant-pat ;; esac\n")
		if r := l.mustRun("users", "remove", "pat"); !strings.Contains(r.stdout, `Revoked the kubeconfig of "pat"`) {
			t.Errorf("remove does not say it revoked the kubeconfig:\n%s", r.stdout)
		}
	})
	t.Run("a participant who never had one", func(t *testing.T) {
		l := add(t, "pat")
		if r := l.mustRun("users", "remove", "pat"); strings.Contains(r.stdout, "Revoked") {
			t.Errorf("remove claims to revoke a kubeconfig nobody had:\n%s", r.stdout)
		}
	})
	t.Run("a cluster that is down", func(t *testing.T) {
		l := add(t, "pat")
		l.clusterDown()
		r := l.mustRun("users", "remove", "pat")
		if !strings.Contains(r.stderr, "would still work when it is back") || !strings.Contains(r.stderr, "kubectl "+revoke) {
			t.Errorf("remove does not say how to revoke the kubeconfig later:\n%s", r.stderr)
		}
		if list := l.mustRun("users", "list"); !strings.Contains(list.stdout, "No users defined") {
			t.Errorf("the user was not removed:\n%s", list.stdout)
		}
	})
	t.Run("a name that cannot have one", func(t *testing.T) {
		l := add(t, "Pat Lee")
		l.clusterDown()
		if r := l.mustRun("users", "remove", "Pat Lee"); strings.Contains(r.stderr, "kubeconfig given to") {
			t.Errorf("remove warns about access nobody had:\n%s", r.stderr)
		}
	})
}
