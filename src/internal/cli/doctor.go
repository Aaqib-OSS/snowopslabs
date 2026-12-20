// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"runtime"
	"strconv"
	"strings"
	"text/tabwriter"

	"github.com/spf13/cobra"

	"github.com/snowops-oss/snowopslabs/internal/capacity"
	"github.com/snowops-oss/snowopslabs/internal/config"
	"github.com/snowops-oss/snowopslabs/internal/toolchain"
)

// doctorCmd checks the user's environment before a cluster build. Each
// failure names the tool, what breaks without it, and how to fix it on this
// platform.
func doctorCmd() *cobra.Command {
	return &cobra.Command{
		Use:   "doctor",
		Short: "Check that your computer can run the lab",
		Long: `Checks every tool SnowOps Labs needs (installed and new enough), that
Docker has enough memory, and, when there is a lab, whether its cluster answers
and its ingress controller runs.

Each problem is reported with the reason it matters and how to fix it. A missing
tool is fixed with 'labctl setup-tools'. A cluster that is not running is a
note, not a problem: 'labctl start' builds one. Exits non-zero if a tool is
missing or out of date or Docker is too small, so it is safe to use as a gate in
a script.`,
		RunE: func(cmd *cobra.Command, _ []string) error {
			return runDoctor(cmd.Context(), cmd.OutOrStdout(), toolchain.NewExec())
		},
	}
}

// runDoctor runs the checks and prints the results to out. It takes a runner
// so tests can use a fake.
func runDoctor(ctx context.Context, out io.Writer, runner toolchain.Runner) error {
	results, err := toolchain.NewPreflight(runner).Check(ctx)
	if err != nil {
		return err
	}

	fmt.Fprintln(out, "SnowOps Labs environment check")
	fmt.Fprintln(out)

	w := tabwriter.NewWriter(out, 0, 0, 3, ' ', 0)
	fmt.Fprintln(w, "TOOL\tSTATUS\tVERSION\tREQUIRED")
	for _, r := range results {
		version := r.Version
		if version == "" {
			version = "-"
		}
		required := r.Required
		if required == "" {
			required = "any"
		}
		fmt.Fprintf(w, "%s\t%s\t%s\t%s\n", r.Binary, statusLabel(r), version, required)
	}
	_ = w.Flush()

	problems, notes := toolFindings(results)
	lab, labErr := config.FindLab(projectDir)
	if labErr != nil {
		problems = append(problems, labErr.Error())
	} else {
		fmt.Fprintf(out, "\nLab:      %s%s\n", lab, labVersionSuffix(config.LabVersion(lab)))
	}
	if line := usageDoctorLine(); line != "" {
		fmt.Fprintf(out, "%s\n", line)
	}
	docker := dockerCapacity(ctx, runner, capacity.Platform{GOOS: runtime.GOOS, WSL: isWSL()})
	if docker.line != "" {
		fmt.Fprintf(out, "\nDocker:   %s\n", docker.line)
	}
	if docker.problem != "" {
		problems = append(problems, docker.problem)
	}
	if docker.note != "" {
		notes = append(notes, docker.note)
	}
	if labErr == nil && docker.res.MemBytes > 0 {
		if note := memoryRequestsNote(ctx, runner, lab, docker.res); note != "" {
			notes = append(notes, note)
		}
		if note := inotifyNote(ctx, runner, lab); note != "" {
			notes = append(notes, note)
		}
	}
	if labErr == nil {
		if labCfg, err := config.Load(lab); err == nil {
			printTarget(ctx, out, runner, labCfg)
			clusterLines, clusterNotes := clusterReport(ctx, runner, labCfg)
			for _, l := range clusterLines {
				fmt.Fprintf(out, "%s\n", l)
			}
			notes = append(notes, clusterNotes...)
		}
	}
	suffix, local := labDomain(lab, labErr)
	if (&config.Config{DomainSuffix: suffix}).NeedsHostsEntries() && !hostsBlockPresent() {
		notes = append(notes, "Ingress hostnames (e.g. http://grafana."+suffix+") won't resolve until you\n"+
			"    run 'labctl hosts add' (one-time, needs sudo). Not needed for the UI at :3939.")
	}

	printBullets(out, "Notes:", "-", notes)
	if isWSL() {
		dir := lab
		if labErr != nil {
			dir = workingDir()
		}
		printBullets(out, "WSL notes:", "-", wslDoctorNotes(dir, suffix, local))
	}
	if len(problems) > 0 {
		printBullets(out, "Problems to fix:", "✗", problems)
		if missingTool(results) {
			fmt.Fprintln(out, "\nInstall the missing tools with: labctl setup-tools")
		}
		fmt.Fprintln(out)
		return fmt.Errorf("%d problem(s) to fix before SnowOps Labs can run", len(problems))
	}

	if len(notes) > 0 {
		fmt.Fprintln(out, "\n✓ Ready to run SnowOps Labs (see the notes above).")
	} else {
		fmt.Fprintln(out, "\n✓ Ready to run SnowOps Labs.")
	}
	return nil
}

// missingTool reports whether a required tool is missing or out of date, so
// doctor can name the command that installs it.
func missingTool(results []toolchain.CheckResult) bool {
	for _, r := range results {
		if !r.OK() {
			return true
		}
	}
	return false
}

// ingressSelectors are the pod labels of an ingress controller, by provider.
func ingressSelectors(provider string) []string {
	switch provider {
	case "traefik":
		return []string{"app.kubernetes.io/name=traefik", "app=traefik"}
	case "nginx":
		return []string{"app.kubernetes.io/name=ingress-nginx", "app.kubernetes.io/component=controller"}
	}
	return []string{"app.kubernetes.io/name=" + provider, "app=" + provider}
}

// clusterReport says whether the lab's cluster answers and whether its ingress
// controller runs, as two report lines. A cluster that is not up is a note
// with the command that builds it, not a problem: doctor is also run before
// the first start.
func clusterReport(ctx context.Context, runner toolchain.Runner, lab *config.Config) (lines, notes []string) {
	kubectl, err := runner.LookPath("kubectl")
	if err != nil {
		return nil, nil // the tool table already reports it
	}
	env := map[string]string{}
	if lab.Kubeconfig != "" {
		env["KUBECONFIG"] = lab.Kubeconfig
	}
	ask := func(args ...string) (string, bool) {
		var buf bytes.Buffer
		res, err := runner.Run(ctx, toolchain.Command{Path: kubectl, Args: args, Env: env, Stdout: &buf})
		return buf.String(), err == nil && res.ExitCode == 0
	}
	if _, ok := ask("cluster-info", "--request-timeout=5s"); !ok {
		return []string{"\nCluster:  not running"},
			[]string{"No lab cluster is running. Build one with: labctl start"}
	}
	lines = []string{"\nCluster:  answers"}
	provider := lab.IngressProvider
	if provider == "" {
		provider = "traefik"
	}
	for _, sel := range ingressSelectors(provider) {
		if pods, ok := ask("get", "pods", "--all-namespaces", "-l", sel, "--no-headers"); ok && strings.Contains(pods, "Running") {
			return append(lines, "Ingress:  "+provider+" is running"), nil
		}
	}
	lines = append(lines, "Ingress:  "+provider+" is not running")
	return lines, []string{"The ingress controller (" + provider + ") is not running. Install it with: labctl platform up ingress/" + provider}
}

// toolFindings splits the tool checks into blocking problems and notes about
// optional tools.
func toolFindings(results []toolchain.CheckResult) (problems, notes []string) {
	problems, notes = []string{}, []string{}
	for _, r := range results {
		switch {
		case r.Detail == "":
		case !r.OK():
			problems = append(problems, r.Detail)
		case r.Status != toolchain.CheckOK:
			notes = append(notes, r.Detail)
		}
	}
	return problems, notes
}

// printBullets prints a titled list, or nothing when items is empty.
func printBullets(out io.Writer, title, bullet string, items []string) {
	if len(items) == 0 {
		return
	}
	fmt.Fprintf(out, "\n%s\n", title)
	for _, item := range items {
		fmt.Fprintf(out, "  %s %s\n", bullet, item)
	}
}

// labDomain is the domain suffix of the lab's hostnames and whether browsers
// resolve it without hosts-file entries. Without a readable lab it reports the
// default, which does.
func labDomain(lab string, labErr error) (string, bool) {
	if labErr == nil {
		if labCfg, err := config.Load(lab); err == nil {
			return labCfg.DomainSuffix, labCfg.ResolvesLocally()
		}
	}
	return "snowops.localhost", true
}

// labVersionSuffix formats a lab's LAB_VERSION for the doctor report.
func labVersionSuffix(version string) string {
	if version == "" {
		return ""
	}
	return " (" + version + ")"
}

// workingDir is the current directory, or "" when it cannot be read; the
// caller then skips the notes that depend on it.
func workingDir() string {
	dir, err := os.Getwd()
	if err != nil {
		return ""
	}
	return dir
}

func statusLabel(r toolchain.CheckResult) string {
	switch r.Status {
	case toolchain.CheckOK:
		return "ok"
	case toolchain.CheckMissing:
		if r.Optional {
			return "missing (optional)"
		}
		return "MISSING"
	case toolchain.CheckOutdated:
		if r.Optional {
			return "outdated (optional)"
		}
		return "OUTDATED"
	default:
		return "unknown"
	}
}

// dockerReport is doctor's view of the Docker engine: a summary line, plus at
// most one blocking problem or one note, and the resources when it could read
// them.
type dockerReport struct {
	line    string
	problem string
	note    string
	res     capacity.Resources
}

// dockerCapacity checks the Docker engine against capacity.Floor. A missing
// docker is left to the tool checks, which already report it.
func dockerCapacity(ctx context.Context, runner toolchain.Runner, p capacity.Platform) dockerReport {
	host := capacity.DetectHost(ctx, runner, p)
	res, err := capacity.Probe(ctx, runner)
	switch {
	case errors.Is(err, capacity.ErrDockerMissing):
		return dockerReport{}
	case errors.Is(err, capacity.ErrNoPermission), errors.Is(err, capacity.ErrWSLIntegration):
		return dockerReport{line: "not usable", problem: fmt.Sprintf("%v. Fix:\n    %s", err, host.AccessHint(err))}
	case errors.Is(err, capacity.ErrDaemonDown) && host.Engine == capacity.EngineColima:
		return dockerReport{line: "not running", note: fmt.Sprintf(
			"colima is not running. 'labctl start' starts it for you at %s, or run:\n    %s",
			capacity.Floor, host.StartHint(capacity.Floor))}
	case errors.Is(err, capacity.ErrDaemonDown):
		return dockerReport{line: "not running", problem: fmt.Sprintf(
			"The Docker daemon is not running. Start it:\n    %s", host.StartHint(capacity.Floor))}
	case err != nil:
		return dockerReport{line: "unknown", note: fmt.Sprintf("Could not read Docker's CPU and memory: %v", err)}
	}
	if short := capacity.Shortfall(res, capacity.Floor); short != "" {
		return dockerReport{line: res.String(), res: res, problem: fmt.Sprintf(
			"%s\n    Below this the API server runs out of memory and every command fails with\n"+
				"    \"TLS handshake timeout\". Fix:\n    %s", short, host.ResizeHint(capacity.Floor))}
	}
	return dockerReport{line: fmt.Sprintf("%s - meets the minimum (%s). Heavier scenarios say what they need.",
		res, capacity.Floor), res: res}
}

// requestsWarnShare is the share of Docker's memory the pods' memory requests
// may reach before doctor warns. Past it, new pods soon stay Pending, or, on a
// cluster whose nodes each offer all of Docker's memory, the VM runs out.
const requestsWarnShare = 0.85

// memoryRequestsNote warns when the memory requests of the pods on the lab's
// local cluster come close to what the Docker engine has. It says nothing when
// the lab runs elsewhere or its cluster does not answer.
func memoryRequestsNote(ctx context.Context, runner toolchain.Runner, lab string, res capacity.Resources) string {
	cfg, err := config.Load(lab)
	if err != nil {
		return ""
	}
	if cfg.Profile != "k3d" && cfg.Profile != "kind" {
		return ""
	}
	requested, err := capacity.Requested(ctx, runner, cfg.Profile+"-"+cfg.ClusterName)
	if err != nil {
		return ""
	}
	engineMiB := int(res.MemBytes / (1 << 20))
	if float64(requested) < requestsWarnShare*float64(engineMiB) {
		return ""
	}
	return fmt.Sprintf("The lab's pods ask for %s GB of memory, %d%% of Docker's %s GB. New pods may\n"+
		"    not fit. Stop a scenario you are done with ('labctl scenario down <name>') first.",
		formatMiB(requested), requested*100/engineMiB, formatMiB(engineMiB))
}

// inotifyNote reports the Docker VM's shared kernel limit even before the
// first k3d node exists. Doctor only reads the value; init performs the repair.
func inotifyNote(ctx context.Context, runner toolchain.Runner, lab string) string {
	cfg, err := config.Load(lab)
	if err != nil || cfg.Profile != "k3d" {
		return ""
	}
	limit, err := capacity.DockerVMInotifyLimit(ctx, runner)
	if err != nil {
		return fmt.Sprintf("Could not inspect Docker VM's fs.inotify.max_user_instances before the first build: %v. "+
			"'labctl start' checks and raises it before creating the k3d cluster.", err)
	}
	if limit >= capacity.InotifyInstances {
		return ""
	}
	return fmt.Sprintf("Docker VM's fs.inotify.max_user_instances is %d; the k3d lab needs %d. "+
		"'labctl start' raises it before creating the cluster.", limit, capacity.InotifyInstances)
}

// formatMiB formats MiB as GB with one decimal, the way doctor shows Docker's
// memory.
func formatMiB(mib int) string {
	return strconv.FormatFloat(float64(mib)/1024, 'f', 1, 64)
}

func init() {
	rootCmd.AddCommand(doctorCmd())
}
