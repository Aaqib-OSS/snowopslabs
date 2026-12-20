// SPDX-License-Identifier: Apache-2.0

package cli

import (
	"fmt"
	"io"
	"slices"

	"github.com/snowops-oss/snowopslabs/internal/config"
)

// legacyDomainSuffixes are the suffixes k3d and kind labs used by default
// before lab hostnames moved under *.localhost. Those names need hosts-file
// entries, and a Windows browser never sees WSL's /etc/hosts.
var legacyDomainSuffixes = []string{"k3d.local", "kind.local"}

// domainMove returns the suffixes a lab's hostnames move from and to, and
// whether they move at all. A local lab moves to the suffix the user set in
// the environment or .env when its record holds another one. A lab still on a
// legacy default moves to <cluster>.localhost unless the user set a suffix.
func domainMove(c *config.Config) (from, to string, moves bool) {
	if !c.LocalIngress() {
		return "", "", false
	}
	from = c.RecordedDomainSuffix
	if from == "" {
		from = c.DomainSuffix
	}
	switch {
	case c.PinnedDomainSuffix != "":
		to = c.PinnedDomainSuffix
	case slices.Contains(legacyDomainSuffixes, from):
		to = c.ClusterName + ".localhost"
	}
	if to == "" || to == from {
		return "", "", false
	}
	return from, to, true
}

// moveDomain moves an existing lab's hostnames in place to the suffix
// domainMove picks: from a legacy default to <cluster>.localhost, which every
// browser resolves to this machine without hosts-file entries, or to the
// suffix the user set. The lab keeps its apps, scenarios and data.
func moveDomain(out io.Writer) error {
	from, to, ok := domainMove(cfg)
	if !ok {
		return nil
	}
	fmt.Fprintf(out, "\n=== Moving lab URLs from *.%s to *.%s ===\n", from, to)
	if err := scriptExec.RunScript("runtimes/_lib/move-domain.sh", cfg.ClusterName, from, to); err != nil {
		return fmt.Errorf("moving the lab's hostnames to *.%s failed: %w\n"+
			"Re-run 'labctl start' to retry, or keep the old names by setting DOMAIN_SUFFIX=%s in .env", to, err, from)
	}
	reloadIngress()
	if !cfg.NeedsHostsEntries() && hostsBlockPresent() {
		fmt.Fprintf(out, "The lab no longer needs its /etc/hosts entries; remove them with 'labctl hosts remove'.\n")
	}
	return nil
}
