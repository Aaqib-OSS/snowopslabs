// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"fmt"

	"github.com/spf13/cobra"
)

var runtimeCmd = &cobra.Command{
	Use:   "runtime",
	Short: "Create or delete the cluster",
}

var runtimeUpCmd = &cobra.Command{
	Use:   "up",
	Short: "Create the cluster (use start)",
	RunE: func(cmd *cobra.Command, args []string) error {
		fmt.Printf("Creating %s cluster '%s'...\n", cfg.Profile, cfg.ClusterName)
		return scriptExec.RunScript(
			fmt.Sprintf("runtimes/%s/up.sh", cfg.Profile),
			cfg.ClusterName,
		)
	},
}

var runtimeDownCmd = &cobra.Command{
	Use:   "down",
	Short: "Delete the cluster (use teardown)",
	RunE: func(cmd *cobra.Command, args []string) error {
		fmt.Printf("Destroying %s cluster...\n", cfg.Profile)
		return scriptExec.RunScript(fmt.Sprintf("runtimes/%s/down.sh", cfg.Profile))
	},
}

var runtimeStatusCmd = &cobra.Command{
	Use:   "status",
	Short: "Show the cluster's state",
	RunE: func(cmd *cobra.Command, args []string) error {
		return scriptExec.RunCommand("kubectl", "cluster-info")
	},
}

func init() {
	runtimeCmd.AddCommand(runtimeUpCmd)
	runtimeCmd.AddCommand(runtimeDownCmd)
	runtimeCmd.AddCommand(runtimeStatusCmd)
	rootCmd.AddCommand(runtimeCmd)
}
