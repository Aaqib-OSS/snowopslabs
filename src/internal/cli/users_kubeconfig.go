// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"context"
	"errors"
	"fmt"
	"net"
	"path/filepath"
	"regexp"
	"strings"
	"time"

	"github.com/spf13/cobra"
	"gopkg.in/yaml.v3"

	"github.com/snowops-oss/snowopslabs/internal/auth"
	"github.com/snowops-oss/snowopslabs/internal/config"
	"github.com/snowops-oss/snowopslabs/internal/k8s"
)

// Names shared with platform/_rbac/participant.yaml, which holds the rules.
const (
	participantNamespace     = "lab-participants"
	participantGroup         = "system:serviceaccounts:" + participantNamespace
	participantBinding       = "lab-participants"
	participantAppRole       = "lab-participant-app"
	participantDashboardRole = "lab-participant-dashboards"
)

// participantManifest is the roles' file, relative to the project root.
var participantManifest = filepath.Join("platform", "_rbac", "participant.yaml")

const (
	participantTokenDuration = 12 * time.Hour
	// minTokenDuration is the shortest token the Kubernetes API issues.
	minTokenDuration = 10 * time.Minute
	// revokeTimeout bounds the call that removes a user's cluster access, so
	// removing a user from a stopped lab does not hang.
	revokeTimeout = 15 * time.Second
)

// serviceAccountName is what Kubernetes accepts after the "participant-" prefix.
var serviceAccountName = regexp.MustCompile(`^[a-z0-9]([-a-z0-9.]*[a-z0-9])?$`)

func usersKubeconfigCmd() *cobra.Command {
	var address string
	var duration time.Duration
	cmd := &cobra.Command{
		Use:   "kubeconfig <name>",
		Short: "Write a participant's own kubeconfig",
		Long: `Write a kubeconfig for one participant of a team server, to stdout. It holds a
token for a ServiceAccount of their own, which can change the apps, read the
rest of the cluster, and cannot read a fault's record or its alert rule, or
change the platform. The rules are in platform/_rbac/participant.yaml.

  labctl users kubeconfig pat > pat.kubeconfig

Deploy the apps first: access is given in the namespaces that exist, so run it
again after deploying another. The token expires after --duration, and
"labctl users remove" ends it within seconds.`,
		Args: cobra.ExactArgs(1),
		RunE: func(cmd *cobra.Command, args []string) error {
			addrs, _ := net.InterfaceAddrs()
			out, note, err := participantKubeconfigFor(cmd.Context(), cfg, args[0], address, addrs, duration)
			if err != nil {
				return err
			}
			if _, err := cmd.OutOrStdout().Write(out); err != nil {
				return err
			}
			fmt.Fprint(cmd.ErrOrStderr(), note)
			return nil
		},
	}
	cmd.Flags().StringVar(&address, "address", "", "this machine's address that participants reach the cluster on (default: the first address labctl ui prints on a network bind)")
	cmd.Flags().DurationVar(&duration, "duration", participantTokenDuration, "how long the token works (at least 10m)")
	return cmd
}

// participantAccount is the name of a user's ServiceAccount. A user name that
// Kubernetes would not accept is an error.
func participantAccount(user string) (string, error) {
	name := "participant-" + user
	if !serviceAccountName.MatchString(user) || strings.Contains(user, "..") || len(name) > 253 {
		return "", fmt.Errorf("user %q cannot have a kubeconfig: its name must be lower-case letters, digits, \"-\" and \".\"; add the person again under such a name with `labctl users add`", user)
	}
	return name, nil
}

// participantKubeconfigFor gives user a ServiceAccount bound to the
// participant roles and returns a kubeconfig that holds its token, with a note
// on what the token reaches.
func participantKubeconfigFor(ctx context.Context, lab *config.Config, user, address string, addrs []net.Addr, duration time.Duration) (out []byte, note string, err error) {
	uf, err := auth.LoadUsersFile(auth.DefaultUsersPath(lab.StateDir))
	if err != nil {
		return nil, "", err
	}
	i := uf.Find(user)
	if i < 0 {
		return nil, "", fmt.Errorf("user %q not found: add them with `labctl users add %s --role participant`", user, user)
	}
	if role := uf.Users[i].Role; role != auth.RoleParticipant {
		return nil, "", fmt.Errorf("user %q has the %s role, and this kubeconfig is for participants: an operator uses `labctl ui kubeconfig`", user, role)
	}
	account, err := participantAccount(user)
	if err != nil {
		return nil, "", err
	}
	if duration < minTokenDuration {
		return nil, "", fmt.Errorf("--duration %s is too short: Kubernetes issues tokens for %s or longer", duration, minTokenDuration)
	}
	team, err := teamKubeconfigFor(ctx, lab, address, addrs)
	if err != nil {
		return nil, "", err
	}
	bound, err := bindParticipants(ctx, lab)
	if err != nil {
		return nil, "", fmt.Errorf("giving participants access to the cluster: %w", err)
	}
	if err := createIfAbsent(ctx, "-n", participantNamespace, "create", "serviceaccount", account); err != nil {
		return nil, "", fmt.Errorf("creating the ServiceAccount of %q: %w", user, err)
	}
	token, err := k8s.RunKubectl(ctx, "-n", participantNamespace, "create", "token", account, "--duration="+duration.String())
	if err != nil {
		return nil, "", fmt.Errorf("issuing a token for %q: %w", user, err)
	}
	out, err = withToken(team, account, token)
	if err != nil {
		return nil, "", err
	}
	if len(bound) == 0 {
		return out, "Warning: no app is deployed, so this kubeconfig can only read. Deploy the app, then run this command again.\n", nil
	}
	return out, fmt.Sprintf("%q can change %s and read the rest of the cluster, for %s.\n", user, strings.Join(bound, ", "), duration), nil
}

// bindParticipants applies the participant roles and binds them in the
// namespace of every deployed app, which it returns, and in the monitoring
// namespace when there is one.
func bindParticipants(ctx context.Context, lab *config.Config) ([]string, error) {
	if _, err := k8s.RunKubectl(ctx, "apply", "-f", filepath.Join(lab.ProjectRoot, participantManifest)); err != nil {
		return nil, err
	}
	bind := func(namespace, role string) (bool, error) {
		if !k8s.NamespaceExists(ctx, namespace) {
			return false, nil
		}
		return true, createIfAbsent(ctx, "-n", namespace, "create", "rolebinding", participantBinding, "--clusterrole="+role, "--group="+participantGroup)
	}
	apps, err := config.ListApps(lab.ProjectRoot)
	if err != nil {
		return nil, err
	}
	var bound []string
	for _, name := range apps {
		app, err := config.LoadAppConfig(lab.ProjectRoot, name)
		if err != nil {
			return nil, err
		}
		namespace := app.Workload().Namespace
		ok, err := bind(namespace, participantAppRole)
		if err != nil {
			return nil, err
		}
		if ok {
			bound = append(bound, namespace)
		}
	}
	if _, err := bind(lab.MonitoringNamespace, participantDashboardRole); err != nil {
		return nil, err
	}
	return bound, nil
}

// createIfAbsent runs a kubectl create and accepts an object that is already
// there.
func createIfAbsent(ctx context.Context, args ...string) error {
	_, err := k8s.RunKubectl(ctx, args...)
	if err != nil && strings.Contains(err.Error(), "already exists") {
		return nil
	}
	return err
}

// withToken returns kubeconfig with its one user replaced by account, which
// authenticates with token. The admin credentials it came with are dropped.
func withToken(kubeconfig []byte, account, token string) ([]byte, error) {
	if token == "" {
		return nil, errors.New("the cluster issued an empty token")
	}
	var doc map[string]any
	if err := yaml.Unmarshal(kubeconfig, &doc); err != nil {
		return nil, fmt.Errorf("reading the lab's kubeconfig: %w", err)
	}
	contexts, _ := doc["contexts"].([]any)
	if len(contexts) != 1 {
		return nil, fmt.Errorf("the lab's kubeconfig holds %d contexts, want exactly 1", len(contexts))
	}
	entry, _ := contexts[0].(map[string]any)
	kubeContext, ok := entry["context"].(map[string]any)
	if !ok {
		return nil, errors.New("the lab's kubeconfig has a context with no settings")
	}
	kubeContext["user"] = account
	doc["users"] = []any{map[string]any{"name": account, "user": map[string]any{"token": token}}}
	return yaml.Marshal(doc)
}

// revokeClusterAccess deletes a removed user's ServiceAccount, which ends
// every token issued for it once the API server's cache of accepted tokens
// expires, about ten seconds later. When the cluster does not answer, the user stays
// removed and a warning names the command that ends the access later.
func revokeClusterAccess(cmd *cobra.Command, user string) {
	account, err := participantAccount(user)
	if err != nil {
		return // such a name never had a ServiceAccount
	}
	ctx, cancel := context.WithTimeout(cmd.Context(), revokeTimeout)
	defer cancel()
	out, err := k8s.RunKubectl(ctx, "-n", participantNamespace, "delete", "serviceaccount", account, "--ignore-not-found", "-o", "name")
	if err != nil {
		fmt.Fprintf(cmd.ErrOrStderr(), "Warning: the cluster did not answer, so a kubeconfig given to %q would still work when it is back. End it then with:\n  kubectl -n %s delete serviceaccount %s --ignore-not-found\n", user, participantNamespace, account)
		return
	}
	if out != "" {
		fmt.Fprintf(cmd.OutOrStdout(), "Revoked the kubeconfig of %q\n", user)
	}
}
