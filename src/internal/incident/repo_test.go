// SPDX-License-Identifier: Apache-2.0

package incident

// These tests check every fault in incidents/: it must meet the fault
// contract, and its inject, resolve and detection scripts must run against a
// stub kubectl.

import (
	"encoding/json"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"testing"

	"github.com/snowops-oss/snowopslabs/internal/tmpl"
	"github.com/snowops-oss/snowopslabs/internal/workload"
)

func repoRoot(t *testing.T) string {
	t.Helper()
	dir, err := os.Getwd()
	if err != nil {
		t.Fatalf("getwd: %v", err)
	}
	for {
		if dirExists(filepath.Join(dir, "incidents")) && dirExists(filepath.Join(dir, "scenarios")) && fileExists(filepath.Join(dir, "Makefile")) {
			return dir
		}
		parent := filepath.Dir(dir)
		if parent == dir {
			t.Skip("repository root not found (running outside the repo checkout)")
		}
		dir = parent
	}
}

func dirExists(p string) bool {
	info, err := os.Stat(p)
	return err == nil && info.IsDir()
}

func fileExists(p string) bool {
	info, err := os.Stat(p)
	return err == nil && !info.IsDir()
}

var shippedFaults = []string{
	"bad-deploy-rollout",
	"config-change-not-live",
	"configmap-mount-shadows-dir",
	"cpu-throttling",
	"crashloop-bad-config",
	"dns-egress-blocked",
	"dns-search-list-overridden",
	"envoy-upstream-reset",
	"exec-format-error",
	"helm-release-stuck",
	"hpa-not-scaling",
	"liveness-checks-dependency",
	"liveness-probe-kill",
	"missing-secret-key",
	"namespace-stuck-terminating",
	"network-blackhole",
	"node-taint-not-tolerated",
	"noisy-neighbor",
	"oom-kill",
	"pending-unschedulable",
	"postgres-too-many-clients",
	"probe-misconfigured",
	"pvc-pending",
	"rbac-forbidden-serviceaccount",
	"service-selector-broken",
	"stale-upstream-ip",
	"stray-pod-behind-service",
	"tls-cert-renewal-failed",
	"volume-permission-denied",
	"webhook-cert-expired",
}

func TestRepoFaults_AllLoadAndValidate(t *testing.T) {
	e := NewEngine(repoRoot(t), "k3d.local")

	for dir, err := range e.LoadErrors() {
		t.Errorf("fault %q failed to load: %v", dir, err)
	}
	loaded := map[string]bool{}
	for _, f := range e.List() {
		loaded[f.Name] = true
	}
	for _, want := range shippedFaults {
		if !loaded[want] {
			t.Errorf("shipped fault %q did not load", want)
		}
	}
}

func TestRepoFaults_HintsHaveProgression(t *testing.T) {
	root := repoRoot(t)
	for _, name := range shippedFaults {
		data, err := os.ReadFile(filepath.Join(root, "incidents", name, "hints.md"))
		if err != nil {
			t.Errorf("%s: %v", name, err)
			continue
		}
		if n := strings.Count(string(data), "## Hint "); n < 3 {
			t.Errorf("%s: %d hints, contract requires at least 3", name, n)
		}
	}
}

const stubKubectl = `#!/usr/bin/env bash
# Stub: log calls, return empty for reads, succeed for writes.
echo "$@" >> "$KUBECTL_LOG"
# Any apply from stdin reads all of it, wherever -n sits, so the writer never gets SIGPIPE.
case " $* " in *" apply "*"-f - "*) cat > /dev/null 2>&1 || true ;; esac
# A fault that issues from the lab CA reads the ingress host and the CA key pair,
# made on first use.
lab_ca() {
  [ -f "$STUB_CA_DIR/ca.crt" ] || openssl req -x509 -newkey rsa:2048 -nodes -days 30 -subj /CN=lab-ca \
    -keyout "$STUB_CA_DIR/ca.key" -out "$STUB_CA_DIR/ca.crt" >/dev/null 2>&1
}
# A fault that edits a Helm release reads it the way Helm stores it in a Secret.
helm_release() {
  printf '%s' '{"name":"go-api","info":{"description":"Install complete","status":"deployed"},"version":1,"namespace":"go-api"}' |
    gzip -c | base64 | tr -d '\n' | base64 | tr -d '\n'
}
case "$*" in
  *"get ingress"*"rules[0].host"*) printf 'app.lab.test' ;;
  *"get node"*"nodeInfo.architecture"*) printf 'arm64' ;;
  *"get deploy"*"containers[0].image}"*) printf 'echo-server:latest' ;;
  *"get secret -l owner=helm"*"status in ("*) ;;
  *"get secret -l owner=helm"*) printf '1\n' ;;
  *"get secret sh.helm.release.v1."*".data.release"*) helm_release ;;
  *"get cluster lab-postgres"*"currentPrimary"*) printf 'lab-postgres-1' ;;
  *"get secret lab-postgres-app"*"username"*) printf 'app' ;;
  *" exec "*"pg_roles"*) echo -1 ;;
  *" exec "*"pg_stat_activity"*) echo 40 ;;
  *"get svc kube-dns"*) printf '10.43.0.10' ;;
  *"get clusterissuer lab-ca-issuer"*"spec.ca.secretName"*) printf 'lab-ca-secret' ;;
  *"get secret lab-ca-secret"*'tls\.crt'*) lab_ca; base64 < "$STUB_CA_DIR/ca.crt" | tr -d '\n' ;;
  *"get secret lab-ca-secret"*'tls\.key'*) lab_ca; base64 < "$STUB_CA_DIR/ca.key" | tr -d '\n' ;;
  # configmap-mount-shadows-dir reads the container name, a running pod and
  # what the pod's /app holds before it mounts over it.
  *"get deploy"*"containers[0].name}"*) printf 'app' ;;
  *"get pods"*"status.phase=Running"*) [ -z "${STUB_APP_POD-}" ] || printf '%s\n' "$STUB_APP_POD" ;;
  *" exec "*"ls -A /app"*) printf 'app\n' ;;
  # volume-permission-denied needs a default StorageClass.
  *"get storageclass"*"is-default-class"*) printf 'true\n' ;;
  # pvc-pending needs a StorageClass the fix can use, and
  # node-taint-not-tolerated a node to reserve and one to leave alone.
  *"get storageclass"*) printf 'storageclass.storage.k8s.io/local-path\n' ;;
  # hpa-not-scaling needs a CPU request to remove, the metrics API and an app
  # that uses enough CPU to scale on.
  *"get deploy"*'{range .spec.template.spec.containers[*]}{.name}{"|"}{.resources.requests.cpu}'*) printf 'app|50m|200m\n' ;;
  *"get apiservice v1beta1.metrics.k8s.io"*) printf 'True' ;;
  *"top pod"*) printf 'app-pod 40m 20Mi\n' ;;
  *"get nodes"*"unschedulable"*) printf 'node-1|True||true|\nnode-2|True|||\n' ;;
esac
exit 0
`

// stubTools stand in for the other binaries fault scripts call, so no test
// reaches a real Helm release or Docker daemon. helm reports one deployed
// revision; docker reports every container stopped by an exec format error,
// as one running a binary built for another CPU architecture is.
var stubTools = map[string]string{
	"helm": `#!/usr/bin/env bash
echo "helm $*" >> "$KUBECTL_LOG.tools"
case "$*" in *" history "*) printf '[{"revision":1,"status":"deployed"}]' ;; esac
exit 0
`,
	"docker": `#!/usr/bin/env bash
echo "docker $*" >> "$KUBECTL_LOG.tools"
[ "$1" != inspect ] || echo false
[ "$1" != logs ] || echo "exec ./app: exec format error"
exit 0
`,
	"k3d":  "#!/usr/bin/env bash\nexit 0\n",
	"kind": "#!/usr/bin/env bash\nexit 0\n",
}

// runWithStubKubectl executes a fault script with a stub kubectl and the
// stubTools on PATH.
func runWithStubKubectl(t *testing.T, script string) (string, string, error) {
	t.Helper()
	binDir := t.TempDir()
	logFile := filepath.Join(binDir, "kubectl.log")
	if err := os.WriteFile(filepath.Join(binDir, "kubectl"), []byte(stubKubectl), 0755); err != nil {
		t.Fatal(err)
	}
	for name, body := range stubTools {
		if err := os.WriteFile(filepath.Join(binDir, name), []byte(body), 0755); err != nil {
			t.Fatal(err)
		}
	}
	cmd := exec.Command("bash", script)
	cmd.Env = append(os.Environ(),
		"PATH="+binDir+string(os.PathListSeparator)+os.Getenv("PATH"),
		"KUBECTL_LOG="+logFile,
		"STUB_CA_DIR="+binDir,
		// With no cluster, a script waiting for its symptom or sampling the
		// workload would wait out each interval. These skip the waits.
		"FAULT_WAIT_SECONDS=0",
		"FAULT_SAMPLE_SECONDS=0",
	)
	// Only the fault that execs into a running pod is given one to find.
	if strings.Contains(script, "/incidents/configmap-mount-shadows-dir/") {
		cmd.Env = append(cmd.Env, "STUB_APP_POD=app-pod")
	}
	out, err := cmd.CombinedOutput()
	log, _ := os.ReadFile(logFile)
	return string(out), string(log), err
}

// TestRepoFaults_ScriptsExecute runs every shipped fault's inject.sh,
// resolve.sh, and detection script against the stub. This catches syntax
// errors, set -e landmines, and unguarded commands without a cluster.
func TestRepoFaults_ScriptsExecute(t *testing.T) {
	root := repoRoot(t)
	e := NewEngine(root, "k3d.local")

	for _, name := range shippedFaults {
		f, err := e.Get(name)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		// inject/resolve must succeed outright; a detection script may
		// legitimately exit 1 (that just means "not resolved") - only
		// abnormal exits (syntax errors, missing commands) fail the test.
		scripts := map[string]bool{"inject.sh": false, "resolve.sh": false}
		if f.Detection.Script != "" {
			scripts[f.Detection.Script] = true
		}
		for script, exitOneOK := range scripts {
			t.Run(name+"/"+script, func(t *testing.T) {
				// Each script runs against its own stub and temp dir, so the
				// faults run side by side and the suite stays inside its time budget.
				t.Parallel()
				out, log, err := runWithStubKubectl(t, filepath.Join(f.Dir, script))
				if err != nil {
					var ee *exec.ExitError
					if exitOneOK && errors.As(err, &ee) && ee.ExitCode() == 1 {
						// fine: check reported "not resolved"
					} else {
						t.Fatalf("script failed: %v\noutput:\n%s", err, out)
					}
				}
				if log == "" {
					t.Fatalf("script never called kubectl - suspicious for a fault script:\n%s", out)
				}
			})
		}
	}
}

// The stub reads all of stdin for any apply from "-f -", wherever the flags sit,
// as kubectl does. A stub that exits unread kills the writer with SIGPIPE, and a
// fault script under pipefail then fails at random.
func TestStubKubectl_DrainsStdinForApply(t *testing.T) {
	binDir := t.TempDir()
	if err := os.WriteFile(filepath.Join(binDir, "kubectl"), []byte(stubKubectl), 0755); err != nil {
		t.Fatal(err)
	}
	calls := []string{"apply -f -", "-n go-api apply -f -", "apply -n monitoring -f -"}
	for _, call := range calls {
		t.Run(call, func(t *testing.T) {
			// More than a pipe buffer, so an unread pipe stops the writer every time.
			cmd := exec.Command("bash", "-c", "set -o pipefail; head -c 1048576 /dev/zero | kubectl "+call)
			cmd.Env = append(os.Environ(),
				"PATH="+binDir+string(os.PathListSeparator)+os.Getenv("PATH"),
				"KUBECTL_LOG="+filepath.Join(binDir, "kubectl.log"))
			if out, err := cmd.CombinedOutput(); err != nil {
				t.Fatalf("kubectl %s with a large manifest on stdin: %v\n%s", call, err, out)
			}
		})
	}
}

// TestRepoFaults_InjectIdempotent runs inject.sh twice; both runs must
// succeed. The stub returns empty output, so both take the not-yet-injected
// path.
func TestRepoFaults_InjectTwiceSucceeds(t *testing.T) {
	root := repoRoot(t)
	e := NewEngine(root, "k3d.local")
	for _, name := range shippedFaults {
		f, _ := e.Get(name)
		t.Run(name, func(t *testing.T) {
			t.Parallel()
			for i := range 2 {
				if out, _, err := runWithStubKubectl(t, filepath.Join(f.Dir, "inject.sh")); err != nil {
					t.Fatalf("inject run %d: %v\n%s", i+1, err, out)
				}
			}
		})
	}
}

// A shared script library lives alongside the faults; it is not a fault and
// must not be reported as one missing its fault.yaml.
func TestRepoFaults_UnderscoreDirsAreNotFaults(t *testing.T) {
	e := NewEngine(repoRoot(t), "k3d.local")
	for _, name := range []string{"_lib"} {
		if _, err := e.Get(name); err == nil {
			t.Errorf("%q loaded as a fault", name)
		}
		if _, reported := e.LoadErrors()[name]; reported {
			t.Errorf("%q was reported as a failed fault load", name)
		}
	}
}

// unexpanded matches one of labctl's own template variables left in rendered
// text. Other template syntaxes a fault carries are not labctl's.
var unexpanded = regexp.MustCompile(`\{\{\s*\.(` + strings.Join(tmpl.FieldNames(), "|") + `)\b`)

// TestRepoFaults_RenderForAnyWorkload renders everything a learner reads of
// each fault (its card, hints and solution) for an app that is not the default
// one. A template variable left in the output, or the default app's name in a
// fault that follows the binding, means that text ignores the binding.
func TestRepoFaults_RenderForAnyWorkload(t *testing.T) {
	root := repoRoot(t)
	e := NewEngine(root, "lab.test")
	bound := workload.Workload{Name: "zz-app", Namespace: "zz-ns", Port: "9999", Metric: "zz_metric"}
	e.Workload = bound

	faults := e.ListBound(bound)
	if len(faults) != len(shippedFaults) {
		t.Fatalf("rendered %d faults, the repository ships %d", len(faults), len(shippedFaults))
	}
	for _, f := range faults {
		card, err := json.Marshal(f)
		if err != nil {
			t.Fatalf("%s: marshal: %v", f.Name, err)
		}
		texts := map[string]string{"fault.yaml": string(card)}
		for _, file := range []string{"hints.md", "solution.md"} {
			raw, err := os.ReadFile(filepath.Join(f.Dir, file))
			if err != nil {
				t.Fatalf("%s: %v", f.Name, err)
			}
			texts[file] = e.ResolveTemplate(string(raw))
		}
		for file, text := range texts {
			t.Run(f.Name+"/"+file, func(t *testing.T) {
				if m := unexpanded.FindString(text); m != "" {
					t.Errorf("an unexpanded template variable reaches the learner: %s", m)
				}
				// A fault whose target pins the default app names it on purpose.
				pinned := f.Target.Workload == workload.DefaultApp
				if i := strings.Index(text, workload.DefaultApp); i >= 0 && !pinned {
					t.Errorf("names %q although bound to %q: …%s…",
						workload.DefaultApp, bound.Name, text[max(0, i-60):min(len(text), i+40)])
				}
			})
		}
	}
}
