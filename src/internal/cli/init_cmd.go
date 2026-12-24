// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bufio"
	"context"
	"errors"
	"fmt"
	"io"
	"runtime"
	"slices"
	"strings"
	"time"

	"github.com/spf13/cobra"

	"github.com/snowops-oss/snowopslabs/internal/capacity"
	"github.com/snowops-oss/snowopslabs/internal/config"
	"github.com/snowops-oss/snowopslabs/internal/k8s"
	"github.com/snowops-oss/snowopslabs/internal/toolchain"
)

// Timeouts for init's closing checks. A restarted cluster brings every pod up
// at once, so the platform gets several minutes to settle.
const (
	podsReadyTimeout  = 6 * time.Minute
	podsReadyInterval = 5 * time.Second
	nodesReadyTimeout = 150 * time.Second
)

// initLean is the --lean flag: the cluster and ingress only.
var initLean bool

var initCmd = &cobra.Command{
	Use:    "init",
	Hidden: true,
	Short:  "Build the full lab (use start --full)",
	Long: `Replaced by 'labctl start' (cluster and ingress, then your first incident) and
'labctl start --full' (also metrics and Grafana). init still works and prints
the command to use instead. After a reboot, init brings an existing lab back
without losing it.

With --lean the platform is the ingress only: no metrics stack and no Grafana.
Add monitoring later with 'labctl platform up'.`,
	RunE: func(cmd *cobra.Command, args []string) error {
		if initLean {
			printMoved(cmd, "labctl start")
		} else {
			printMoved(cmd, "labctl start --full")
		}
		if err := runInit(cmd, args, initLean); err != nil {
			return err
		}
		printPostInitHints(cmd.OutOrStdout(), initLean)
		afterInit(cmd)
		return nil
	},
}

// runInit builds the lab: tools, Docker check, cluster, platform and the checks
// that prove it answers. It does not print the closing hints, so `labctl start`
// can end with its own. A lean lab has the cluster and ingress only.
func runInit(cmd *cobra.Command, args []string, lean bool) error {
	ctx, out := cmd.Context(), cmd.OutOrStdout()

	fmt.Fprintln(out, "=== Setting up tools ===")
	if err := scriptExec.RunScript("bootstrap/setup-tools.sh", cfg.Profile); err != nil {
		return fmt.Errorf("setup-tools failed: %w", err)
	}

	if cfg.Profile != "incluster" {
		platform := capacity.Platform{GOOS: runtime.GOOS, WSL: isWSL()}
		runner := toolchain.NewExec()
		if err := preflightDocker(ctx, out, runner, platform); err != nil {
			return err
		}
		if cfg.Profile == "k3d" {
			if err := preflightK3DInotify(ctx, out, runner); err != nil {
				return err
			}
		}
	}

	fmt.Fprintln(out, "\n=== Creating runtime ===")
	if err := scriptExec.RunScript(fmt.Sprintf("runtimes/%s/up.sh", cfg.Profile), cfg.ClusterName); err != nil {
		return fmt.Errorf("bringing up the cluster failed: %w", err)
	}
	reloadIngress()
	if err := requireNetwork(ctx); err != nil {
		return err
	}

	// An existing lab has nothing to install, and helm upgrades would race
	// pods that are still restarting, so it only waits for them instead.
	if namespaces, ok := baselineDeployed(ctx, baselineComponents(lean)); ok {
		fmt.Fprintln(out, "\n=== Platform already installed - waiting for it to be ready ===")
		if err := waitPodsReady(ctx, out, namespaces); err != nil {
			return err
		}
	} else {
		fmt.Fprintln(out, "\n=== Installing platform ===")
		if err := platformInstall(cmd, args, lean); err != nil {
			return err
		}
	}
	if err := checkClusterHealthy(ctx, out); err != nil {
		return err
	}
	if err := moveDomain(out); err != nil {
		return err
	}
	// Both checks go through Grafana, which a lean lab does not install.
	if !lean {
		if err := ensureIngressReachable(ctx, out); err != nil {
			return err
		}
		if err := ensureGrafanaQueriesPrometheus(ctx, out); err != nil {
			return err
		}
	}
	return nil
}

// requireNetwork fails when a lab built with CNI_PROVIDER=none still has no
// network plugin: nothing labctl would install next could start.
func requireNetwork(ctx context.Context) error {
	if cfg.CNIProvider != "none" {
		return nil
	}
	nodes, err := k8s.NotReadyNodes(ctx)
	if err != nil {
		return fmt.Errorf("reading the nodes of a cluster built without a network plugin: %w", err)
	}
	if len(nodes) == 0 {
		return nil
	}
	return errors.New("the cluster is up, but it has no network plugin (CNI_PROVIDER=none), so nothing can run on it yet.\n" +
		"Install one yourself, or let the lab: labctl platform up network/cilium\n" +
		"Then re-run 'labctl start'")
}

// preflightDocker fails when the Docker engine cannot be reached or is below
// capacity.Floor, with the command that fixes it on the user's setup. It never
// changes the engine itself.
func preflightDocker(ctx context.Context, out io.Writer, runner toolchain.Runner, p capacity.Platform) error {
	fmt.Fprintln(out, "\n=== Checking Docker resources ===")
	host := capacity.DetectHost(ctx, runner, p)
	res, err := capacity.Probe(ctx, runner)
	switch {
	case errors.Is(err, capacity.ErrNoPermission), errors.Is(err, capacity.ErrWSLIntegration):
		return fmt.Errorf("%w.\nFix it, then re-run 'labctl start':\n  %s", err, host.AccessHint(err))
	case errors.Is(err, capacity.ErrDockerMissing), errors.Is(err, capacity.ErrDaemonDown):
		return fmt.Errorf("%w.\nStart it, then re-run 'labctl start':\n  %s", err, host.StartHint(capacity.Floor))
	case err != nil:
		return fmt.Errorf("reading Docker's CPU and memory: %w", err)
	}
	if short := capacity.Shortfall(res, capacity.Floor); short != "" {
		return fmt.Errorf("docker is too small for the lab. %s\n"+
			"labctl does not resize a running Docker engine, because that would stop your other containers.\n"+
			"Resize it, then re-run 'labctl start':\n  %s", short, host.ResizeHint(capacity.Floor))
	}
	fmt.Fprintf(out, "Docker has %s (minimum %s).\n", res, capacity.Floor)
	return nil
}

// preflightK3DInotify checks the Docker VM's shared kernel before k3d creates
// its first node. Unlike the existing per-container repair, this works on a
// fresh VM where no k3d container exists yet.
func preflightK3DInotify(ctx context.Context, out io.Writer, runner toolchain.Runner) error {
	limit, err := capacity.RaiseDockerVMInotifyLimit(ctx, runner)
	if err != nil {
		return fmt.Errorf("checking Docker VM's fs.inotify.max_user_instances before creating the k3d cluster: %w\n"+
			"Make sure Docker can run privileged containers and pull the alpine image, then re-run 'labctl start'", err)
	}
	if limit < capacity.InotifyInstances {
		fmt.Fprintf(out, "Raised Docker VM's fs.inotify.max_user_instances from %d to %d.\n", limit, capacity.InotifyInstances)
	} else {
		fmt.Fprintf(out, "Docker VM's fs.inotify.max_user_instances is %d (required %d).\n", limit, capacity.InotifyInstances)
	}
	return nil
}

// platformComponent names a platform provider by category and provider.
type platformComponent struct {
	category string
	provider string
}

// baselineComponents is the platform `init` installs: Grafana, plus the
// configured ingress and metrics providers. A lean lab has the ingress only.
func baselineComponents(lean bool) []platformComponent {
	var components []platformComponent
	if !lean {
		components = append(components, platformComponent{category: "monitoring", provider: "grafana"})
	}
	if cfg.IngressProvider != "" {
		components = append(components, platformComponent{category: "ingress", provider: cfg.IngressProvider})
	}
	if cfg.MetricsProvider != "" && !lean {
		components = append(components, platformComponent{category: "monitoring/metrics", provider: cfg.MetricsProvider})
	}
	return components
}

// baselineDeployed reports whether every component has a deployed Helm
// release, and returns the namespaces they run in.
func baselineDeployed(ctx context.Context, components []platformComponent) ([]string, bool) {
	namespaces := make([]string, 0, len(components))
	for _, c := range components {
		p, err := reg.GetProvider(c.category, c.provider)
		if err != nil || !k8s.HelmReleaseDeployed(ctx, p.Namespace(), p.Name) {
			return nil, false
		}
		if !slices.Contains(namespaces, p.Namespace()) {
			namespaces = append(namespaces, p.Namespace())
		}
	}
	return namespaces, true
}

// waitPodsReady polls until every pod in namespaces is Ready. It re-reads the
// pod list on each poll because pods are replaced while a cluster settles.
func waitPodsReady(ctx context.Context, out io.Writer, namespaces []string) error {
	ctx, cancel := context.WithTimeout(ctx, podsReadyTimeout)
	defer cancel()
	ticker := time.NewTicker(podsReadyInterval)
	defer ticker.Stop()
	for _, ns := range namespaces {
		for {
			ready, total, _ := k8s.NamespaceHealth(ctx, ns)
			if total > 0 && ready == total {
				break
			}
			select {
			case <-ctx.Done():
				return fmt.Errorf("only %d of %d platform pods in %q are Ready: %w\n"+
					"See which with 'kubectl get pods -n %s'. "+
					"Pending or OOMKilled pods mean Docker is short of memory ('labctl doctor')",
					ready, total, ns, ctx.Err(), ns)
			case <-ticker.C:
			}
		}
	}
	fmt.Fprintln(out, "Platform pods are Ready.")
	return nil
}

// checkClusterHealthy confirms the API answers and every node is Ready, so
// `init` only reports success for a lab that works.
func checkClusterHealthy(ctx context.Context, out io.Writer) error {
	fmt.Fprintln(out, "\n=== Checking the lab ===")
	if err := k8s.Reachable(ctx); err != nil {
		return fmt.Errorf("the cluster is not answering: %w\n"+
			"Docker running out of memory is the usual cause. "+
			"Check with 'labctl doctor', then re-run 'labctl start'", err)
	}
	ctx, cancel := context.WithTimeout(ctx, nodesReadyTimeout+30*time.Second)
	defer cancel()
	timeout := fmt.Sprintf("--timeout=%s", nodesReadyTimeout)
	if _, err := k8s.RunKubectl(ctx, "wait", "--for=condition=Ready", "node", "--all", timeout); err != nil {
		return fmt.Errorf("not every node became Ready: %w\nSee which with 'kubectl get nodes', then re-run 'labctl start'", err)
	}
	fmt.Fprintln(out, "API server ready; all nodes Ready.")
	return nil
}

// printPostInitHints prints the lab's URLs and next steps. It reloads the
// ports and domain suffix first, because the runtime records the ones the
// cluster actually uses. A lean lab has no Grafana or Prometheus to point at,
// so it says how to add them.
func printPostInitHints(out io.Writer, lean bool) {
	if fresh, err := config.Load(cfg.ProjectRoot); err == nil {
		cfg.HTTPPort, cfg.HTTPSPort, cfg.DomainSuffix = fresh.HTTPPort, fresh.HTTPSPort, fresh.DomainSuffix
	}
	fmt.Fprintln(out, "\n=== Lab is up ===")
	if lean {
		fmt.Fprintln(out, "\n  A small lab: the cluster and ingress, no metrics and no Grafana yet.")
		fmt.Fprintln(out, "  A scenario that needs them asks before it adds them.")
		fmt.Fprintln(out, "")
	} else {
		fmt.Fprintf(out, "\n  Grafana:     %s   (admin / admin)\n", cfg.IngressURL("grafana"))
		fmt.Fprintf(out, "  Prometheus:  %s\n", cfg.IngressURL("prometheus"))
	}
	fmt.Fprintln(out, "  labctl UI:   run 'labctl ui', then open http://localhost:3939")
	if cfg.HTTPPort != "" && cfg.HTTPPort != "80" {
		fmt.Fprintf(out, "\nPort 80 was taken, so the lab's ingress listens on %s; every URL and check uses it.\n", cfg.HTTPPort)
	}
	if cfg.NeedsHostsEntries() && !hostsBlockPresent() {
		fmt.Fprintln(out, "\nTo open those URLs in your browser, add the lab hostnames to /etc/hosts")
		fmt.Fprintln(out, "(one-time, needs sudo):  labctl hosts add")
	}
	printSteps(out, initNextSteps(scenarioChoices(context.Background()), lean))
	fmt.Fprintln(out, "\nAfter a reboot, 'labctl start' brings the lab back.")
}

// initNextSteps is the Next block after init: a first incident, a scenario
// and the web UI. A lean lab is never pointed at a scenario that needs
// Grafana.
func initNextSteps(scenarios []scenarioChoice, lean bool) []nextStep {
	steps := []nextStep{{"labctl start", "your first incident: a broken app to fix"}}
	if c, ok := chooseScenario(scenarios, lean); ok {
		steps = append(steps, scenarioStep(c))
	}
	return append(steps, nextStep{"labctl ui", "the lab in your browser"})
}

var teardownCmd = &cobra.Command{
	Use:   "teardown",
	Short: "Delete the cluster and everything in it",
	Long: `Deletes the lab's cluster and everything in it: apps, platform components,
the active incident and scenarios. It asks first; --yes skips the question,
which a script without a terminal must pass. 'labctl reset' keeps the cluster.`,
	Args: cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		ok, err := confirmDelete(cmd.InOrStdin(), cmd.OutOrStdout(), "labctl teardown --yes", teardownYes, stdinIsTerminal())
		if !ok {
			return err
		}
		return runTeardown(cmd, args)
	},
}

// runTeardown removes everything and deletes the cluster, without asking.
func runTeardown(cmd *cobra.Command, args []string) error {
	// Deactivate scenarios and incidents before removing the platform and
	// apps they depend on.
	fmt.Println("=== Deactivating scenarios and incidents ===")
	if cleared := scenes.DeactivateAll(); len(cleared) > 0 {
		fmt.Printf("Deactivated scenarios: %s\n", strings.Join(cleared, ", "))
	}
	if incEng != nil {
		if fault := incEng.ClearActiveState(); fault != "" {
			fmt.Printf("Deactivated incident: %s\n", fault)
		}
	}

	fmt.Println("\n=== Destroying all apps ===")
	apps, _ := config.ListApps(cfg.ProjectRoot)
	for _, app := range apps {
		fmt.Printf("Destroying %s...\n", app)
		_ = scriptExec.RunScript("src/engine/deploy.sh", "destroy", app)
	}

	// A failed uninstall does not stop the teardown: destroying the
	// cluster next removes whatever is left.
	fmt.Println("\n=== Removing platform ===")
	if err := platformDownRun(cmd, args); err != nil {
		fmt.Printf("Warning: %v\n", err)
	}

	fmt.Println("\n=== Destroying runtime ===")
	return scriptExec.RunScript(fmt.Sprintf("runtimes/%s/down.sh", cfg.Profile))
}

// errNotConfirmed is matched by the error a delete returns when it was not
// confirmed.
var errNotConfirmed = errors.New("not confirmed")

// notConfirmedError says how to confirm. It matches errNotConfirmed and reads
// without a "not confirmed" suffix.
type notConfirmedError struct{ confirmed string }

func (e notConfirmedError) Error() string {
	return "this deletes the cluster and everything in it; to confirm, run: " + e.confirmed
}

func (e notConfirmedError) Is(target error) bool { return target == errNotConfirmed }

// confirmDelete asks before the cluster is deleted. yes skips the question; on
// a terminal only "yes" goes ahead; without a terminal it fails with the
// command that confirms, so a script never hangs or deletes by accident.
func confirmDelete(in io.Reader, out io.Writer, confirmed string, yes, terminal bool) (bool, error) {
	if yes {
		return true, nil
	}
	if !terminal {
		return false, notConfirmedError{confirmed}
	}
	fmt.Fprint(out, "This deletes the cluster and everything in it. Type 'yes' to continue: ")
	line, _ := bufio.NewReader(in).ReadString('\n')
	if strings.TrimSpace(line) != "yes" {
		fmt.Fprintln(out, "Aborted. Nothing was deleted.")
		return false, nil
	}
	return true, nil
}

// resetRebuild and resetYes are the flags of `labctl reset`.
var resetRebuild, resetYes bool

// teardownYes is the --yes flag of `labctl teardown`.
var teardownYes bool

var resetCmd = &cobra.Command{
	Use:   "reset",
	Short: "Return the lab to what start builds",
	Long: `Puts the lab back to what 'labctl start' builds, and keeps the cluster: it
undoes the active incident, deactivates scenarios, stops traffic, and removes
the apps and platform components that start does not build. The cluster, the
ingress and the app start deploys stay. It says what it keeps and removes, then
asks you to confirm; --yes skips the question.

--rebuild deletes the cluster and builds it again, which takes a few minutes. A
lab that had metrics and Grafana gets them back.`,
	Args: cobra.NoArgs,
	RunE: func(cmd *cobra.Command, args []string) error {
		if resetRebuild {
			return runResetRebuild(cmd, args)
		}
		noticeOnce(cmd, "reset-keeps-cluster", resetNotice)
		return runReset(cmd, resetYes)
	},
}

// runResetRebuild deletes the cluster and builds it again as start does: the
// cluster and ingress, plus metrics and Grafana when the lab had them.
func runResetRebuild(cmd *cobra.Command, args []string) error {
	ok, err := confirmDelete(cmd.InOrStdin(), cmd.OutOrStdout(), "labctl reset --rebuild --yes", resetYes, stdinIsTerminal())
	if !ok {
		return err
	}
	_, full := baselineDeployed(cmd.Context(), baselineComponents(false))
	if err := runTeardown(cmd, args); err != nil {
		fmt.Printf("Warning during teardown: %v\n", err)
	}
	if err := runInit(cmd, nil, !full); err != nil {
		return err
	}
	printPostInitHints(cmd.OutOrStdout(), !full)
	afterInit(cmd)
	return nil
}

var setupToolsCmd = &cobra.Command{
	Use:   "setup-tools",
	Short: "Install kubectl, helm, k3d or kind, and a container runtime",
	Long: `Install the tools SnowOps Labs needs, version-pinned from versions.env, for the
active PROFILE. This is the same step 'labctl start' runs first; use it on its own
to prepare a machine without creating a cluster. Equivalent to 'make setup-tools'.`,
	RunE: func(cmd *cobra.Command, args []string) error {
		return scriptExec.RunScript("bootstrap/setup-tools.sh", cfg.Profile)
	},
}

func init() {
	initCmd.Flags().BoolVar(&initLean, "lean", false, "cluster and ingress only: no metrics, no Grafana (lighter, faster)")
	resetCmd.Flags().BoolVar(&resetRebuild, "rebuild", false, "delete the cluster and build it again")
	resetCmd.Flags().BoolVarP(&resetYes, "yes", "y", false, "skip the confirmation question")
	teardownCmd.Flags().BoolVarP(&teardownYes, "yes", "y", false, "delete without asking")
	rootCmd.AddCommand(initCmd)
	rootCmd.AddCommand(teardownCmd)
	rootCmd.AddCommand(resetCmd)
	rootCmd.AddCommand(setupToolsCmd)
}
