// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"github.com/spf13/cobra"
)

var checkCmd = &cobra.Command{
	Use:   "check",
	Short: "Check the cluster, ingress and tools (use doctor)",
}

var checkToolsCmd = &cobra.Command{
	Use:   "tools",
	Short: "Check that the required tools are installed",
	RunE: func(cmd *cobra.Command, args []string) error {
		return scriptExec.RunScript("src/engine/check.sh", "tools")
	},
}

var checkClusterCmd = &cobra.Command{
	Use:   "cluster",
	Short: "Check that the cluster answers",
	RunE: func(cmd *cobra.Command, args []string) error {
		return scriptExec.RunScript("src/engine/check.sh", "cluster")
	},
}

var checkIngressCmd = &cobra.Command{
	Use:   "ingress",
	Short: "Check that the ingress controller is running",
	RunE: func(cmd *cobra.Command, args []string) error {
		return scriptExec.RunScript("src/engine/check.sh", "ingress")
	},
}

func init() {
	checkCmd.AddCommand(checkToolsCmd)
	checkCmd.AddCommand(checkClusterCmd)
	checkCmd.AddCommand(checkIngressCmd)
	rootCmd.AddCommand(checkCmd)
}
