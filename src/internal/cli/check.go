// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"github.com/spf13/cobra"
)

var checkCmd = &cobra.Command{
	Use:    "check",
	Hidden: true,
	Short:  "Check the cluster, ingress and tools (use doctor)",
}

// checkMoved is the notice every check subcommand prints before it runs.
func checkMoved(cmd *cobra.Command) { printMoved(cmd, "labctl doctor") }

var checkToolsCmd = &cobra.Command{
	Use:   "tools",
	Short: "Check that the required tools are installed",
	RunE: func(cmd *cobra.Command, args []string) error {
		checkMoved(cmd)
		return scriptExec.RunScript("src/engine/check.sh", "tools")
	},
}

var checkClusterCmd = &cobra.Command{
	Use:   "cluster",
	Short: "Check that the cluster answers",
	RunE: func(cmd *cobra.Command, args []string) error {
		checkMoved(cmd)
		return scriptExec.RunScript("src/engine/check.sh", "cluster")
	},
}

var checkIngressCmd = &cobra.Command{
	Use:   "ingress",
	Short: "Check that the ingress controller is running",
	RunE: func(cmd *cobra.Command, args []string) error {
		checkMoved(cmd)
		return scriptExec.RunScript("src/engine/check.sh", "ingress")
	},
}

func init() {
	checkCmd.AddCommand(checkToolsCmd)
	checkCmd.AddCommand(checkClusterCmd)
	checkCmd.AddCommand(checkIngressCmd)
	rootCmd.AddCommand(checkCmd)
}
