// pro-requests - the realm's collector of PRO key requests for the ministry
// (embassy-tgbot/context/PRO_STATE_TRIAL.md 10). The ministry's proreq timer
// runs "prorequests -uuid <brigade> ..." here every few seconds for the paid
// PRO brigades of this realm; this tool finds each brigade's control node in
// vgrealm, runs the node verb "prorequests -id <base32> ..." there over SSH
// once per node (keydesk pro_requests.sh hands the spooled requests up and
// moves them to taken/) and prints the merged document:
//
//	{"code":200,"status":"ok","requests":[{"brigade_id":"<base32>","action":"issue|revoke","kind":"basic|unlim","good_id":"...","request_id":"...","created_at":"...","control_ip":"10.30.x.y"}],"errors":["..."]}
//
// A node or a brigade that fails is reported in errors and skipped; the
// ministry retries on its next poll. Nothing is written anywhere on the realm.
//
//	pro-requests -uuid <uuid> [-uuid <uuid> ...] [-ch]
package main

import (
	"bytes"
	"context"
	"encoding/base32"
	"encoding/json"
	"errors"
	"flag"
	"fmt"
	"log"
	"net/netip"
	"os"
	"path/filepath"
	"sort"
	"strings"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/vpngen/dc-mgmt/internal/kdlib"
	"golang.org/x/crypto/ssh"
)

const (
	defaultBrigadesSchema = "brigades"
	defaultDatabaseURL    = "postgresql:///vgrealm"
	sshkeyRemoteUsername  = "_serega_"
	sshkeyDefaultPath     = "/etc/vg-dc-vpnapi"
	defaultLogTag         = "pro-requests"
)

var (
	errInvalidArgs = errors.New("invalid args")
	LogTag         = setLogTag()
)

func setLogTag() string {
	executable, err := os.Executable()
	if err != nil {
		return defaultLogTag
	}

	return filepath.Base(executable)
}

// nodeRequest is one entry of a node's answer; control_ip is added here.
type nodeRequest struct {
	BrigadeID string `json:"brigade_id"`
	Kind      string `json:"kind"`
	RequestID string `json:"request_id"`
	CreatedAt string `json:"created_at"`
	ControlIP string `json:"control_ip,omitempty"`
	// Action "" / issue: a new key of Kind; revoke: switch the partner key
	// GoodID off (the brigadier's own switch-off from the keydesk). Carried
	// as the node sent them; the ministry decides.
	Action string `json:"action,omitempty"`
	GoodID string `json:"good_id,omitempty"`
}

type nodeAnswer struct {
	Code     int           `json:"code"`
	Status   string        `json:"status"`
	Requests []nodeRequest `json:"requests"`
}

type answer struct {
	Code     int           `json:"code"`
	Status   string        `json:"status"`
	Requests []nodeRequest `json:"requests"`
	Errors   []string      `json:"errors"`
}

// uuidList collects repeated -uuid flags.
type uuidList []uuid.UUID

func (l *uuidList) String() string { return fmt.Sprint([]uuid.UUID(*l)) }

func (l *uuidList) Set(v string) error {
	id, err := uuid.Parse(strings.TrimSpace(v))
	if err != nil {
		return fmt.Errorf("uuid %q: %w", v, err)
	}

	*l = append(*l, id)

	return nil
}

func main() {
	ids, chunked, err := parseArgs(os.Args[1:])
	if err != nil {
		log.Fatalf("%s: Can't parse args: %s\n", LogTag, err)
	}

	sshKeyFilename, dbname, err := readConfigs()
	if err != nil {
		log.Fatalf("%s: Can't read configs: %s\n", LogTag, err)
	}

	sshconf, err := kdlib.CreateSSHConfig(sshKeyFilename, sshkeyRemoteUsername, kdlib.SSHDefaultTimeOut)
	if err != nil {
		log.Fatalf("%s: Can't create ssh configs: %s\n", LogTag, err)
	}

	db, err := createDBPool(dbname)
	if err != nil {
		log.Fatalf("%s: Can't create db pool: %s\n", LogTag, err)
	}
	defer db.Close()

	out := answer{Code: 200, Status: "ok", Requests: []nodeRequest{}, Errors: []string{}}

	// brigades grouped by their control node
	byNode := map[netip.Addr][]string{}

	for _, id := range ids {
		controlIP, err := checkBrigade(db, id.String())
		if err != nil {
			out.Errors = append(out.Errors, fmt.Sprintf("brigade %s: %s", id, err))

			continue
		}

		byNode[controlIP] = append(byNode[controlIP], base32.StdEncoding.WithPadding(base32.NoPadding).EncodeToString(id[:]))
	}

	nodes := make([]netip.Addr, 0, len(byNode))
	for ip := range byNode {
		nodes = append(nodes, ip)
	}

	sort.Slice(nodes, func(i, j int) bool { return nodes[i].Less(nodes[j]) })

	for _, ip := range nodes {
		reqs, err := collect(sshconf, ip, byNode[ip])
		if err != nil {
			out.Errors = append(out.Errors, fmt.Sprintf("%s: %s", ip, err))

			continue
		}

		out.Requests = append(out.Requests, reqs...)
	}

	payload, err := json.Marshal(out)
	if err != nil {
		log.Fatalf("%s: Can't marshal: %s\n", LogTag, err)
	}

	if chunked {
		// one chunk, as the other dispatcher tools print for the bot
		fmt.Printf("%x\r\n%s\r\n0\r\n\r\n", len(payload), payload)

		return
	}

	fmt.Printf("%s\n", payload)
}

func parseArgs(args []string) ([]uuid.UUID, bool, error) {
	fs := flag.NewFlagSet("pro-requests", flag.ContinueOnError)

	var ids uuidList

	fs.Var(&ids, "uuid", "brigade id (uuid); repeat for several brigades")
	chunked := fs.Bool("ch", false, "chunked output")

	if err := fs.Parse(args); err != nil {
		return nil, false, err
	}

	if fs.NArg() != 0 || len(ids) == 0 {
		return nil, false, fmt.Errorf("at least one -uuid, nothing else: %w", errInvalidArgs)
	}

	return ids, *chunked, nil
}

func readConfigs() (string, string, error) {
	sshKeyFilename, err := kdlib.LookupForSSHKeyfile(os.Getenv("SSH_KEY"), sshkeyDefaultPath)
	if err != nil {
		return "", "", fmt.Errorf("lookup for ssh key: %w", err)
	}

	dbURL := os.Getenv("DB_URL")
	if dbURL == "" {
		dbURL = defaultDatabaseURL
	}

	return sshKeyFilename, dbURL, nil
}

// checkBrigade - the brigade's main control node, as turnon-pro finds it.
func checkBrigade(db *pgxpool.Pool, brigadeID string) (netip.Addr, error) {
	ctx := context.Background()
	emptyIP := netip.Addr{}

	tx, err := db.Begin(ctx)
	if err != nil {
		return emptyIP, fmt.Errorf("begin: %w", err)
	}
	defer tx.Rollback(ctx)

	var controlIP netip.Addr

	sqlGetControlIP := `
	SELECT
		control_ip
	FROM %s
	WHERE
		brigade_id=$1
	AND
		main=true
	`

	if err = tx.QueryRow(ctx,
		fmt.Sprintf(sqlGetControlIP, (pgx.Identifier{defaultBrigadesSchema, "meta_brigades"}.Sanitize())),
		brigadeID,
	).Scan(&controlIP); err != nil {
		return emptyIP, fmt.Errorf("brigade query: %w", err)
	}

	return controlIP, nil
}

// nodeCommand - the dispatcher line on the node; the ids are base32 of parsed uuids, so the line is safe.
func nodeCommand(ids []string) string {
	sorted := append([]string(nil), ids...)
	sort.Strings(sorted)

	var b strings.Builder

	b.WriteString("prorequests")

	for _, id := range sorted {
		b.WriteString(" -id ")
		b.WriteString(id)
	}

	return b.String()
}

// collect runs the node verb and parses its answer.
func collect(sshconf *ssh.ClientConfig, controlIP netip.Addr, ids []string) ([]nodeRequest, error) {
	cmd := nodeCommand(ids)

	client, err := ssh.Dial("tcp", fmt.Sprintf("%s:22", controlIP), sshconf)
	if err != nil {
		return nil, fmt.Errorf("ssh dial %s#%s:22: %w", sshkeyRemoteUsername, controlIP, err)
	}
	defer client.Close()

	session, err := client.NewSession()
	if err != nil {
		return nil, fmt.Errorf("ssh session: %w", err)
	}
	defer session.Close()

	var b, e bytes.Buffer

	// a node must not be able to balloon the realm's or the ministry's job
	session.Stdout = &limitedWriter{w: &b, n: answerMax}
	session.Stderr = &limitedWriter{w: &e, n: 64 * 1024}

	defer func() {
		if errstr := strings.TrimSpace(e.String()); errstr != "" {
			for _, line := range strings.Split(errstr, "\n") {
				fmt.Fprintf(os.Stderr, "%s: | %s\n", LogTag, line)
			}
		}
	}()

	if err := session.Run(cmd); err != nil {
		return nil, fmt.Errorf("ssh run: %w", err)
	}

	return parseNodeAnswer(b.Bytes(), controlIP.String())
}

// answerMax caps a node's answer; a legitimate one is a few hundred bytes.
const answerMax = 1 << 20

// limitedWriter keeps the first n bytes and swallows the rest.
type limitedWriter struct {
	w *bytes.Buffer
	n int
}

func (l *limitedWriter) Write(p []byte) (int, error) {
	if l.n > 0 {
		keep := p
		if len(keep) > l.n {
			keep = keep[:l.n]
		}

		l.w.Write(keep)
		l.n -= len(keep)
	}

	return len(p), nil
}

func parseNodeAnswer(out []byte, controlIP string) ([]nodeRequest, error) {
	var a nodeAnswer
	if err := json.Unmarshal(bytes.TrimSpace(out), &a); err != nil {
		return nil, fmt.Errorf("node answer: %w: %.200s", err, out)
	}

	if a.Code != 200 {
		return nil, fmt.Errorf("node answered %d %s", a.Code, a.Status)
	}

	for i := range a.Requests {
		a.Requests[i].ControlIP = controlIP
	}

	return a.Requests, nil
}

func createDBPool(dburl string) (*pgxpool.Pool, error) {
	config, err := pgxpool.ParseConfig(dburl)
	if err != nil {
		return nil, fmt.Errorf("conn string: %w", err)
	}

	pool, err := pgxpool.NewWithConfig(context.Background(), config)
	if err != nil {
		return nil, fmt.Errorf("create pool: %w", err)
	}

	return pool, nil
}
