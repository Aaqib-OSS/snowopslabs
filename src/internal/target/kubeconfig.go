// SPDX-License-Identifier: Apache-2.0

package target

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/snowops-oss/snowopslabs/internal/toolchain"
)

// KubeconfigFile is the name of the lab's own kubeconfig in its state
// directory (<Home>/state/<cluster>). It holds exactly one context, so every
// run can use it without choosing a context.
const KubeconfigFile = "kubeconfig"

// Runtime profiles that create a cluster the lab owns.
const (
	ProviderK3d       = "k3d"
	ProviderKind      = "kind"
	ProviderIncluster = "incluster"
)

// UserKubeconfigEnv holds the KUBECONFIG the user started labctl with, so the
// runtime scripts can still merge the lab's context into the user's own
// kubeconfig once KUBECONFIG itself points at the lab.
const UserKubeconfigEnv = "SNOWOPS_USER_KUBECONFIG"

// UserKubeconfig is the KUBECONFIG the user started labctl with: the one
// recorded before labctl pointed KUBECONFIG at the lab, else the current one.
func UserKubeconfig() string {
	if v, ok := os.LookupEnv(UserKubeconfigEnv); ok {
		return v
	}
	return os.Getenv("KUBECONFIG")
}

// kubectlTimeout bounds each kubectl call made here; none of them needs the
// cluster to answer.
const kubectlTimeout = 20 * time.Second

// ExpectedContext is the kubeconfig context a local provider creates for
// cluster: k3d-<cluster> and kind-<cluster>. Any other provider names its
// context with override (KUBECONFIG_CONTEXT); with none, the result is empty.
func ExpectedContext(provider, cluster, override string) string {
	switch provider {
	case ProviderK3d:
		return "k3d-" + cluster
	case ProviderKind:
		return "kind-" + cluster
	default:
		return override
	}
}

// EnsureKubeconfig makes sure the lab's kubeconfig exists at path. k3d and
// kind write the file in up.sh, so an existing one is kept; a missing one, as
// in a lab from before the file existed, is cut from the user's kubeconfig
// (userKubeconfig, or kubectl's default when empty) for kubeContext. Any other
// provider never writes it, so it is cut again on every call and rotated
// credentials reach the lab; if that fails, a file already there stays. An
// address of 0.0.0.0 becomes 127.0.0.1, as in up.sh. A context that is not in
// the user's kubeconfig is an error that says to run labctl start.
func EnsureKubeconfig(ctx context.Context, runner toolchain.Runner, provider, path, kubeContext, userKubeconfig string) error {
	existing := false
	if info, err := os.Stat(path); err == nil && info.Size() > 0 {
		existing = true
	}
	if existing && (provider == ProviderK3d || provider == ProviderKind || provider == ProviderIncluster) {
		return nil
	}
	err := cutKubeconfig(ctx, runner, path, kubeContext, userKubeconfig)
	if err != nil && existing {
		return nil
	}
	return err
}

// cutKubeconfig writes the one context kubeContext from the user's kubeconfig
// to path.
func cutKubeconfig(ctx context.Context, runner toolchain.Runner, path, kubeContext, userKubeconfig string) error {
	if kubeContext == "" {
		return errors.New("no kubeconfig context is known for this lab; set KUBECONFIG_CONTEXT in .env to the cluster's context, then run: labctl start")
	}
	kubectl, err := runner.LookPath("kubectl")
	if err != nil {
		return fmt.Errorf("finding kubectl to create %s: %w; install it, then run: labctl doctor", path, err)
	}

	ctx, cancel := context.WithTimeout(ctx, kubectlTimeout)
	defer cancel()
	cmd := toolchain.Command{
		Path: kubectl,
		Args: []string{"config", "view", "--minify", "--flatten", "--context", kubeContext},
	}
	if userKubeconfig != "" {
		cmd.Env = map[string]string{"KUBECONFIG": userKubeconfig}
	}
	var out, errOut bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &errOut
	if _, err := runner.Run(ctx, cmd); err != nil || strings.TrimSpace(out.String()) == "" {
		return fmt.Errorf("kubectl has no context %q, so labctl cannot find this lab's cluster; run: labctl start", kubeContext)
	}
	// 0.0.0.0 is a bind-all address; connecting to it stalls on macOS.
	data := bytes.ReplaceAll(out.Bytes(), []byte("0.0.0.0"), []byte("127.0.0.1"))
	return writePrivate(path, data)
}

// writePrivate writes data to path with mode 0600 through a temporary file, so
// a reader never sees half a kubeconfig.
func writePrivate(path string, data []byte) error {
	dir := filepath.Dir(path)
	if err := os.MkdirAll(dir, 0o750); err != nil {
		return fmt.Errorf("creating %s: %w", dir, err)
	}
	tmp, err := os.CreateTemp(dir, KubeconfigFile+".tmp-*")
	if err != nil {
		return fmt.Errorf("creating a temporary kubeconfig in %s: %w", dir, err)
	}
	defer func() { _ = os.Remove(tmp.Name()) }()
	if _, err := tmp.Write(data); err != nil {
		_ = tmp.Close()
		return fmt.Errorf("writing %s: %w", path, err)
	}
	if err := tmp.Close(); err != nil {
		return fmt.Errorf("writing %s: %w", path, err)
	}
	if err := os.Rename(tmp.Name(), path); err != nil {
		return fmt.Errorf("installing %s: %w", path, err)
	}
	return nil
}

// userKubeconfigPath is the kubeconfig a read of the user's own contexts uses:
// userKubeconfig, or the default one when empty. The default is named outright
// because the process's own KUBECONFIG may by now be the lab's.
func userKubeconfigPath(userKubeconfig string) (string, error) {
	if userKubeconfig != "" {
		return userKubeconfig, nil
	}
	home, err := os.UserHomeDir()
	if err != nil {
		return "", fmt.Errorf("locating the default kubeconfig: %w", err)
	}
	return filepath.Join(home, ".kube", "config"), nil
}

// UserContext is the current kubectl context in the user's own kubeconfig
// (userKubeconfig, or kubectl's default when empty), which is not the lab's.
// An empty result with no error means the user has no current context.
func UserContext(ctx context.Context, runner toolchain.Runner, userKubeconfig string) (string, error) {
	kubectl, err := runner.LookPath("kubectl")
	if err != nil {
		return "", err
	}
	ctx, cancel := context.WithTimeout(ctx, kubectlTimeout)
	defer cancel()

	userKubeconfig, err = userKubeconfigPath(userKubeconfig)
	if err != nil {
		return "", err
	}
	cmd := toolchain.Command{
		Path: kubectl,
		Args: []string{"config", "current-context"},
		Env:  map[string]string{"KUBECONFIG": userKubeconfig},
	}
	var out bytes.Buffer
	cmd.Stdout = &out
	if _, err := runner.Run(ctx, cmd); err != nil {
		if _, ok := errors.AsType[*toolchain.ExitError](err); ok {
			return "", nil
		}
		return "", err
	}
	return strings.TrimSpace(out.String()), nil
}

// ContextExists reports whether the user's own kubeconfig (userKubeconfig, or
// kubectl's default when empty) has a context named name.
func ContextExists(ctx context.Context, runner toolchain.Runner, userKubeconfig, name string) (bool, error) {
	kubectl, err := runner.LookPath("kubectl")
	if err != nil {
		return false, err
	}
	ctx, cancel := context.WithTimeout(ctx, kubectlTimeout)
	defer cancel()

	userKubeconfig, err = userKubeconfigPath(userKubeconfig)
	if err != nil {
		return false, err
	}
	cmd := toolchain.Command{
		Path: kubectl,
		Args: []string{"config", "get-contexts", name, "--no-headers"},
		Env:  map[string]string{"KUBECONFIG": userKubeconfig},
	}
	if _, err := runner.Run(ctx, cmd); err != nil {
		if _, ok := errors.AsType[*toolchain.ExitError](err); ok {
			return false, nil
		}
		return false, err
	}
	return true, nil
}
