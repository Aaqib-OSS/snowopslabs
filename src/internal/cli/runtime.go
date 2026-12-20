// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"fmt"

	"github.com/spf13/cobra"
)

var runtimeCmd = &cobra.Command{
	Use:   "runtime",
	Short: "Show the cluster's state",
}

var runtimeUpCmd = &cobra.Command{
	Use:    "up",
	Hidden: true,
	Short:  "Create the cluster (use start)",
	RunE: func(cmd *cobra.Command, args []string) error {
		printMoved(cmd, "labctl start")
		fmt.Printf("Creating %s cluster '%s'...\n", cfg.Profile, cfg.ClusterName)
		return scriptExec.RunScript(
			fmt.Sprintf("runtimes/%s/up.sh", cfg.Profile),
			cfg.ClusterName,
		)
	},
}

var runtimeDownCmd = &cobra.Command{
	Use:    "down",
	Hidden: true,
	Short:  "Delete the cluster (use teardown)",
	RunE: func(cmd *cobra.Command, args []string) error {
		printMoved(cmd, "labctl teardown")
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
