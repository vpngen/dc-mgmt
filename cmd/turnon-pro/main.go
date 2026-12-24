// turnon-pro - the realm's relay of the ministry's PRO decision to the
// brigade's node (mirror of turnon-vip). The dispatcher (ssh_command.sh) maps
// "proon ..." to "turnon-pro ... -on" and "prooff ..." to "turnon-pro ... -off";
// this tool finds the brigade's control node in vgrealm and runs
// "proon|prooff -id <base32> [-state <s>] [-until <t>]" there over SSH, where
// keydesk's turnon_pro.sh takes the same options.
//
//	turnon-pro (-id <base32> | -uuid <uuid>) -on  [-state trial|paid]           [-until <RFC 3339|YYYY-MM-DD>]
//	turnon-pro (-id <base32> | -uuid <uuid>) -off [-state expired|cancelled|none]
package main

import (
	"bytes"
	"context"
	"encoding/base32"
	"errors"
	"flag"
	"fmt"
	"log"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/vpngen/dc-mgmt/internal/kdlib"

	"golang.org/x/crypto/ssh"
)

const (
	defaultBrigadesSchema = "brigades"
)

const (
	sshkeyRemoteUsername = "_serega_"
	sshkeyDefaultPath    = "/etc/vg-dc-vpnapi"
)

const (
	defaultDatabaseURL = "postgresql:///vgrealm"
)

var (
	errInvalidArgs   = errors.New("invalid args")
	ErrOnlyOneAction = errors.New("only one action: on or off")
	ErrBadState      = errors.New("state does not match the action")
	ErrBadUntil      = errors.New("until: want RFC 3339 or YYYY-MM-DD")
)

var LogTag = setLogTag()

const defaultLogTag = "turnon-pro"

func setLogTag() string {
	executable, err := os.Executable()
	if err != nil {
		return defaultLogTag
	}

	return filepath.Base(executable)
}

// request is what goes to the node.
type request struct {
	brigadeID string // base32, as nodes name brigades
	id        string // uuid, as the realm database names them
	on        bool
	state     string
	until     string
	user      string // billing user the brigade is bound to at the partner (ministry billinguser), "" = its own id
}

func main() {
	req, err := parseArgs(os.Args[1:])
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

	controlIP, err := checkBrigade(db, req.id)
	if err != nil {
		log.Fatalf("%s: Can't check brigade: %s\n", LogTag, err)
	}

	// The realm's mark first (2026-12-24): the mover reads brigades.pro_brigades
	// to bring PRO brigades onto the PRO servers, and a brigade that took PRO on
	// an ordinary node cannot be switched there (the plain keydesk has no proon),
	// so the mark must not wait for the node. ckpro keeps relaying until the
	// node answers; once the mover has moved the brigade, the next relay lands.
	if err := recordPro(db, req); err != nil {
		log.Fatalf("%s: Can't record the PRO mark in the realm database: %s\n", LogTag, err)
	}

	if err := proize(sshconf, controlIP, req.nodeCommand()); err != nil {
		log.Fatalf("%s: Can't switch PRO on the node (the realm mark is recorded, ckpro relays again): %s\n", LogTag, err)
	}
}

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
		fmt.Sprintf(sqlGetControlIP,
			(pgx.Identifier{defaultBrigadesSchema, "meta_brigades"}.Sanitize()),
		),
		brigadeID,
	).Scan(
		&controlIP,
	); err != nil {
		return emptyIP, fmt.Errorf("brigade query: %w", err)
	}

	return controlIP, nil
}

// sqlRecordPro - the realm's own copy of the ministry's decision, read by
// pro-outside-scan.sh / pro-batch-move.sh (patch 050-pro-brigades).
const sqlRecordPro = `
	INSERT INTO %s (brigade_id, state, until, updated_at)
	VALUES ($1, $2, $3, now() AT TIME ZONE 'UTC')
	ON CONFLICT (brigade_id) DO UPDATE SET
		state = EXCLUDED.state,
		until = EXCLUDED.until,
		updated_at = EXCLUDED.updated_at
`

// recordPro upserts brigades.pro_brigades: on -> the state given (trial or
// paid, default paid), off -> the state given (expired, cancelled or none,
// default cancelled). The mover moves trial and paid brigades onto the PRO
// servers; an ended brigade stays where it is (Yusup, 2026-12-22), the row
// only tells the story. A repeated relay is harmless. Written before the node
// is reached, so a brigade on a node without the PRO keydesk is still listed
// for the mover.
func recordPro(db *pgxpool.Pool, req request) error {
	state := req.state

	switch {
	case req.on && state == "":
		state = "paid"
	case !req.on && state == "":
		state = "cancelled"
	}

	var until any

	if req.until != "" {
		t, err := time.Parse(time.RFC3339, req.until)
		if err != nil {
			return fmt.Errorf("until: %w", err)
		}

		until = t.UTC()
	}

	ctx := context.Background()

	if _, err := db.Exec(ctx,
		fmt.Sprintf(sqlRecordPro, (pgx.Identifier{defaultBrigadesSchema, "pro_brigades"}.Sanitize())),
		req.id, state, until,
	); err != nil {
		return fmt.Errorf("upsert: %w", err)
	}

	return nil
}

// nodeCommand - the dispatcher line run on the node; every part was
// validated by parseArgs (the line is a shell command on the other side).
func (r request) nodeCommand() string {
	verb := "prooff"
	if r.on {
		verb = "proon"
	}

	cmd := fmt.Sprintf("%s -id %s", verb, r.brigadeID)

	if r.state != "" {
		cmd += " -state " + r.state
	}

	if r.until != "" {
		cmd += " -until " + r.until
	}

	if r.user != "" && r.on {
		cmd += " -user " + r.user
	}

	return cmd
}

func proize(sshconf *ssh.ClientConfig, control_ip netip.Addr, cmd string) error {
	fmt.Fprintf(os.Stderr, "%s: %s#%s:22 -> %s\n", LogTag, sshkeyRemoteUsername, control_ip, cmd)

	client, err := ssh.Dial("tcp", fmt.Sprintf("%s:22", control_ip), sshconf)
	if err != nil {
		return fmt.Errorf("ssh dial: %w", err)
	}
	defer client.Close()

	session, err := client.NewSession()
	if err != nil {
		return fmt.Errorf("ssh session: %w", err)
	}
	defer session.Close()

	var b, e bytes.Buffer

	session.Stdout = &b
	session.Stderr = &e

	defer func() {
		switch errstr := e.String(); errstr {
		case "":
			fmt.Fprintf(os.Stderr, "%s: SSH Session StdErr: empty\n", LogTag)
		default:
			fmt.Fprintf(os.Stderr, "%s: SSH Session StdErr:\n", LogTag)
			for _, line := range strings.Split(errstr, "\n") {
				fmt.Fprintf(os.Stderr, "%s: | %s\n", LogTag, line)
			}
		}
	}()

	if err := session.Run(cmd); err != nil {
		return fmt.Errorf("ssh run: %w", err)
	}

	return nil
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

func parseArgs(args []string) (request, error) {
	fs := flag.NewFlagSet("turnon-pro", flag.ContinueOnError)
	brigadeID := fs.String("id", "", "brigadier_id in base32 form")
	brigadeUUID := fs.String("uuid", "", "brigadier_id in uuid form")
	actionOn := fs.Bool("on", false, "set pro brigade (state trial or paid)")
	actionOff := fs.Bool("off", false, "unset pro brigade (state expired, cancelled or none)")
	state := fs.String("state", "", "PRO state decided by the ministry: trial | paid | expired | cancelled | none")
	until := fs.String("until", "", "end of the trial or paid period, RFC 3339 or YYYY-MM-DD (UTC)")
	user := fs.String("user", "", "billing user id the brigade is bound to at the partner (uuid); absent = the brigade's own id")

	if err := fs.Parse(args); err != nil {
		return request{}, err
	}

	if (*actionOn && *actionOff) || (!*actionOn && !*actionOff) {
		return request{}, ErrOnlyOneAction
	}

	req := request{on: *actionOn}

	switch {
	case *brigadeID != "" && *brigadeUUID == "":
		// brigadeID must be base32 decodable.
		buf, err := base32.StdEncoding.WithPadding(base32.NoPadding).DecodeString(*brigadeID)
		if err != nil {
			return request{}, fmt.Errorf("id base32: %s: %w", *brigadeID, err)
		}

		id, err := uuid.FromBytes(buf)
		if err != nil {
			return request{}, fmt.Errorf("id uuid: %s: %w", *brigadeID, err)
		}

		req.brigadeID, req.id = *brigadeID, id.String()
	case *brigadeUUID != "" && *brigadeID == "":
		id, err := uuid.Parse(*brigadeUUID)
		if err != nil {
			return request{}, fmt.Errorf("id uuid: %s: %w", *brigadeUUID, err)
		}

		req.brigadeID, req.id = base32.StdEncoding.WithPadding(base32.NoPadding).EncodeToString(id[:]), id.String()
	default:
		return request{}, fmt.Errorf("one of -id or -uuid: %w", errInvalidArgs)
	}

	var err error

	req.state, err = checkState(req.on, *state)
	if err != nil {
		return request{}, err
	}

	req.until, err = checkUntil(req.on, *until)
	if err != nil {
		return request{}, err
	}

	if u := strings.TrimSpace(*user); u != "" {
		id, err := uuid.Parse(u)
		if err != nil {
			return request{}, fmt.Errorf("user %q: %w", u, errInvalidArgs)
		}

		req.user = id.String()
	}

	return req, nil
}

// checkState - -on takes trial or paid, -off takes expired, cancelled or none;
// empty is passed as empty (the node applies its default).
func checkState(on bool, state string) (string, error) {
	state = strings.ToLower(strings.TrimSpace(state))

	switch {
	case state == "":
		return "", nil
	case on && (state == "trial" || state == "paid"):
		return state, nil
	case !on && (state == "expired" || state == "cancelled" || state == "none"):
		return state, nil
	default:
		return "", fmt.Errorf("%w: %q with -on=%v", ErrBadState, state, on)
	}
}

// checkUntil - the period end is only meaningful with -on; it is forwarded
// in the normalized RFC 3339 form (UTC).
func checkUntil(on bool, until string) (string, error) {
	until = strings.TrimSpace(until)
	if until == "" {
		return "", nil
	}

	if !on {
		return "", fmt.Errorf("%w: -until makes no sense with -off", ErrBadUntil)
	}

	if t, err := time.Parse(time.RFC3339, until); err == nil {
		return t.UTC().Format(time.RFC3339), nil
	}

	if t, err := time.Parse("2006-01-02", until); err == nil {
		return t.UTC().Format(time.RFC3339), nil
	}

	return "", fmt.Errorf("%w: %q", ErrBadUntil, until)
}

func readConfigs() (string, string, error) {
	dbURL := os.Getenv("DB_URL")
	if dbURL == "" {
		dbURL = defaultDatabaseURL
	}

	sshKeyFilename, err := kdlib.LookupForSSHKeyfile(os.Getenv("SSH_KEY"), sshkeyDefaultPath)
	if err != nil {
		return "", "", fmt.Errorf("lookup for ssh key: %w", err)
	}

	return sshKeyFilename, dbURL, nil
}
