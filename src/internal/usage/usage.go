// SPDX-License-Identifier: Apache-2.0

// Package usage holds the opt-in anonymous usage counts: the saved setting,
// the one-time consent question, the local outbox and the bounded send. With
// counts off nothing is recorded and no connection is opened. Sending never
// prints and never changes what a command does.
package usage

import (
	"bufio"
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strings"
	"time"

	"github.com/mattn/go-isatty"
)

// Environment variables that steer usage counts.
const (
	// EnvOff set to "off" turns counts off for the process.
	EnvOff = "SNOWOPS_USAGE"
	// EnvURL points labctl at another receiver; an empty value sends nowhere.
	EnvURL = "SNOWOPS_USAGE_URL"
	// EnvDoNotTrack set to "1" turns counts off for the process.
	EnvDoNotTrack = "DO_NOT_TRACK"
	// EnvCI set to any value stops the consent question.
	EnvCI = "CI"
)

const (
	// DefaultURL is the receiver the maintainers run.
	DefaultURL = "https://usage.labs.snowops.net/v1/events"
	// Deadline bounds one send. Every send opens a new connection, so it has to
	// fit DNS, TCP, TLS and the answer from a receiver on another continent.
	Deadline = 2 * time.Second
	// MaxOutbox is how many events the outbox keeps; older ones go first.
	MaxOutbox = 100
	// MaxAgeDays is how many days back the receiver takes an event. It refuses
	// a whole batch over one older event.
	MaxAgeDays = 2

	// External is the item sent for anything from an external content root.
	External = "external"

	settingFile = "usage.json"
	outboxFile  = "usage-outbox.jsonl"
	firstPrefix = "usage-first-"

	dayFormat = "2006-01-02"
)

// Prompt is the consent question, word for word.
const Prompt = "Send anonymous usage counts to the SnowOps Labs maintainers? They show\n" +
	"which first steps work and where people get stuck. See what is sent with\n" +
	"`labctl usage show`. [y/N]"

// Event names what happened.
type Event string

// The events labctl sends.
const (
	InitSucceeded   Event = "init_succeeded"
	FaultResolved   Event = "fault_resolved"
	ModulePassed    Event = "module_passed"
	ChallengePassed Event = "challenge_passed"
)

// Events lists every event, in the order the docs give them.
var Events = []Event{InitSucceeded, FaultResolved, ModulePassed, ChallengePassed}

// Payload is one event as it is sent: these are all the fields.
type Payload struct {
	Event   Event  `json:"event"`
	First   bool   `json:"first"`
	Version string `json:"version"`
	OS      string `json:"os"`
	Arch    string `json:"arch"`
	Profile string `json:"profile"`
	Item    string `json:"item,omitempty"`
	Day     string `json:"day"`
}

// Setting is what $SNOWOPS_HOME/usage.json holds.
type Setting struct {
	Enabled bool `json:"enabled"`
	Asked   bool `json:"asked"`
}

// itemRe is the shape of a catalog name. Anything else is sent as external.
var itemRe = regexp.MustCompile(`^[a-z0-9][a-z0-9-]{0,63}$`)

// Client is one labctl process's view of usage counts. Every field but Home
// has a working default from New; tests replace them.
type Client struct {
	// Home is $SNOWOPS_HOME, where the setting, markers and outbox live.
	Home    string
	Version string
	Profile string
	// LookupEnv reads the environment; it tells unset from empty.
	LookupEnv func(string) (string, bool)
	// Now is the clock; the day is its UTC date.
	Now func() time.Time
	// HTTP posts the outbox. Its Timeout is replaced by Deadline.
	HTTP *http.Client
	// Terminal reports whether stdin and stdout are both terminals.
	Terminal func() bool
	GOOS     string
	GOARCH   string
}

// New returns a Client for the machine labctl runs on.
func New(home, version, profile string) *Client {
	return &Client{
		Home:      home,
		Version:   version,
		Profile:   profile,
		LookupEnv: os.LookupEnv,
		Now:       time.Now,
		Terminal:  stdioIsTerminal,
		GOOS:      runtime.GOOS,
		GOARCH:    runtime.GOARCH,
	}
}

// stdioIsTerminal is true when both stdin and stdout are terminals. It uses
// isatty because /dev/null is a character device but not a terminal.
func stdioIsTerminal() bool {
	return isatty.IsTerminal(os.Stdin.Fd()) && isatty.IsTerminal(os.Stdout.Fd())
}

// SettingPath is the file that holds the saved setting.
func (c *Client) SettingPath() string { return filepath.Join(c.Home, settingFile) }

// OutboxPath is the file that holds events not yet acknowledged.
func (c *Client) OutboxPath() string { return filepath.Join(c.Home, outboxFile) }

// URL is where events are posted. An empty URL means nowhere.
func (c *Client) URL() string {
	if v, ok := c.LookupEnv(EnvURL); ok {
		return v
	}
	return DefaultURL
}

// get reads an environment variable, empty when unset.
func (c *Client) get(name string) string {
	v, _ := c.LookupEnv(name)
	return v
}

// Load reads the saved setting. A missing or unreadable file is the default:
// off and not asked.
func (c *Client) Load() Setting {
	var s Setting
	data, err := os.ReadFile(c.SettingPath())
	if err != nil || json.Unmarshal(data, &s) != nil {
		return Setting{}
	}
	return s
}

func (c *Client) save(s Setting) error {
	if err := os.MkdirAll(c.Home, 0o750); err != nil {
		return fmt.Errorf("creating %s: %w", c.Home, err)
	}
	data, err := json.Marshal(s)
	if err != nil {
		return err
	}
	if err := os.WriteFile(c.SettingPath(), append(data, '\n'), 0o600); err != nil {
		return fmt.Errorf("saving %s: %w", c.SettingPath(), err)
	}
	return nil
}

// Override names the environment variable that forces counts off for this
// process, or "" when none does.
func (c *Client) Override() string {
	switch {
	case strings.EqualFold(strings.TrimSpace(c.get(EnvOff)), "off"):
		return EnvOff + "=off"
	case c.get(EnvDoNotTrack) == "1":
		return EnvDoNotTrack + "=1"
	}
	return ""
}

// Enabled reports whether events are recorded and sent: saved on, with no
// override.
func (c *Client) Enabled() bool {
	return c.Override() == "" && c.Load().Enabled
}

// Set saves the choice. Turning counts off also deletes the outbox.
func (c *Client) Set(on bool) error {
	if !on {
		if err := os.Remove(c.OutboxPath()); err != nil && !errors.Is(err, os.ErrNotExist) {
			return fmt.Errorf("deleting %s: %w", c.OutboxPath(), err)
		}
	}
	return c.save(Setting{Enabled: on, Asked: true})
}

// Ask puts the consent question to a terminal once and saves the answer. It
// asks nothing when the question was asked before, when CI or an off override
// is set, or when stdin or stdout is not a terminal; in those cases nothing is
// saved, so a later run in a terminal can still ask. Only y or yes turns
// counts on. It returns whether the question was asked.
func (c *Client) Ask(in io.Reader, out io.Writer) bool {
	if c.Load().Asked || c.Override() != "" || c.get(EnvCI) != "" || !c.Terminal() {
		return false
	}
	fmt.Fprintf(out, "\n%s ", Prompt)
	line, _ := bufio.NewReader(in).ReadString('\n')
	answer := strings.ToLower(strings.TrimSpace(line))
	on := answer == "y" || answer == "yes"
	if err := c.save(Setting{Enabled: on, Asked: true}); err != nil {
		fmt.Fprintln(out)
		return true
	}
	if on {
		fmt.Fprintln(out, "Usage counts are on. Turn them off any time with `labctl usage off`.")
	} else {
		fmt.Fprintln(out, "Usage counts stay off. Turn them on any time with `labctl usage on`.")
	}
	return true
}

// Item is the item field for a catalog name: the name itself when builtin and
// shaped like a catalog name, "external" otherwise.
func Item(name string, builtin bool) string {
	if !builtin || !itemRe.MatchString(name) {
		return External
	}
	return name
}

// Preview is the payload that would be sent for event now. first is true while
// the event has not been recorded on this machine. An item is dropped for
// init_succeeded, which names nothing.
func (c *Client) Preview(ev Event, item string) Payload {
	p := Payload{
		Event:   ev,
		First:   !c.seen(ev),
		Version: c.Version,
		OS:      c.GOOS,
		Arch:    c.GOARCH,
		Profile: c.Profile,
		Day:     c.Now().UTC().Format(dayFormat),
	}
	if ev != InitSucceeded {
		p.Item = item
	}
	return p
}

// Line is the JSON a payload is written and sent as.
func Line(p Payload) []byte {
	data, err := json.Marshal(p)
	if err != nil {
		return nil // a struct of strings and a bool always marshals
	}
	return data
}

func (c *Client) markerPath(ev Event) string { return filepath.Join(c.Home, firstPrefix+string(ev)) }

func (c *Client) seen(ev Event) bool {
	_, err := os.Stat(c.markerPath(ev))
	return err == nil
}

// Record appends an event to the outbox when counts are on and a receiver is
// set, and drops kept events that are too old to send. With counts off it does
// nothing at all. Failures are swallowed: a command never fails because of a
// count.
func (c *Client) Record(ev Event, item string) {
	if !c.Enabled() || c.URL() == "" {
		return
	}
	p := c.Preview(ev, item)
	if os.MkdirAll(c.Home, 0o750) != nil {
		return
	}
	lines := append(c.sendable(c.readOutbox()), string(Line(p)))
	if len(lines) > MaxOutbox {
		lines = lines[len(lines)-MaxOutbox:]
	}
	if c.writeOutbox(lines) != nil {
		return
	}
	_ = os.WriteFile(c.markerPath(ev), nil, 0o600)
}

// sendable keeps the lines the receiver still takes: whole events from the last
// MaxAgeDays days.
func (c *Client) sendable(lines []string) []string {
	oldest := c.Now().UTC().AddDate(0, 0, -MaxAgeDays).Format(dayFormat)
	return slices.DeleteFunc(lines, func(l string) bool {
		var p Payload
		return json.Unmarshal([]byte(l), &p) != nil || p.Day < oldest
	})
}

func (c *Client) readOutbox() []string {
	data, err := os.ReadFile(c.OutboxPath())
	if err != nil {
		return nil
	}
	var lines []string
	for l := range strings.SplitSeq(string(data), "\n") {
		if strings.TrimSpace(l) != "" {
			lines = append(lines, l)
		}
	}
	return lines
}

// writeOutbox replaces the outbox, or removes it when lines is empty.
func (c *Client) writeOutbox(lines []string) error {
	if len(lines) == 0 {
		if err := os.Remove(c.OutboxPath()); err != nil && !errors.Is(err, os.ErrNotExist) {
			return err
		}
		return nil
	}
	tmp := c.OutboxPath() + ".tmp"
	if err := os.WriteFile(tmp, []byte(strings.Join(lines, "\n")+"\n"), 0o600); err != nil {
		return err
	}
	return os.Rename(tmp, c.OutboxPath())
}

// Flush posts the outbox once, within Deadline, and removes what the receiver
// acknowledged. It never prints, never retries and ignores every failure, so
// what stays in the outbox is tried at the end of the next command that
// records an event. With counts off, or no receiver, it opens no connection.
func (c *Client) Flush() {
	url := c.URL()
	if !c.Enabled() || url == "" {
		return
	}
	lines := c.readOutbox()
	if len(lines) == 0 {
		return
	}
	body := "[" + strings.Join(lines, ",") + "]"

	ctx, cancel := context.WithTimeout(context.Background(), Deadline)
	defer cancel()
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, url, bytes.NewReader([]byte(body)))
	if err != nil {
		return
	}
	req.Header.Set("Content-Type", "application/json")
	// The only header sent is the content type: no client name.
	req.Header.Set("User-Agent", "")
	client := c.HTTP
	if client == nil {
		client = &http.Client{Transport: &http.Transport{Proxy: http.ProxyFromEnvironment, DisableKeepAlives: true}}
	}
	resp, err := client.Do(req) //nolint:gosec // G704: the receiver URL is the user's own setting
	if err != nil {
		return
	}
	defer func() { _ = resp.Body.Close() }()
	_, _ = io.Copy(io.Discard, io.LimitReader(resp.Body, 1<<10))
	if resp.StatusCode != http.StatusAccepted {
		return
	}
	// Drop what was sent; anything appended since stays.
	rest := c.readOutbox()
	if len(rest) >= len(lines) {
		rest = rest[len(lines):]
	} else {
		rest = nil
	}
	_ = c.writeOutbox(rest)
}
