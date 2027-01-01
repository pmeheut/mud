// mudedit-relay lets MudEdit open files on other machines from a link.
//
// One copy runs as a server that only passes messages on; one runs on each
// machine that has files, and opens connections to the server, never the
// reverse. See README.md.
package main

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"errors"
	"flag"
	"fmt"
	"log"
	"net/http"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"regexp"
	"strings"
	"syscall"
	"time"
)

const usage = `usage: mudedit-relay <command>

On your machines:
  setup [-name NAME] https://SERVER   first machine: creates the group's secret
  code                                prints the code that lets a machine join
  join [-name NAME]                   other machines: asks for that code
  install                             starts the agent now and at every login
  agent                               answers for the shared files, in this terminal
  share FILE...                       prints a link that opens each file
  unshare FILE...                     ends it
  shares                              lists the shared files

On the server:
  serve [-listen ADDR] [-app-id ID] -token-hash HASH
`

func main() {
	if len(os.Args) < 2 {
		fmt.Fprint(os.Stderr, usage)
		os.Exit(2)
	}
	if err := command(os.Args[1], os.Args[2:]); err != nil {
		fmt.Fprintln(os.Stderr, "mudedit-relay:", err)
		os.Exit(1)
	}
}

var namePattern = regexp.MustCompile("^[A-Za-z0-9][A-Za-z0-9._-]{0,62}$")

func command(name string, args []string) error {
	flags := flag.NewFlagSet(name, flag.ExitOnError)
	host, _ := os.Hostname()
	host, _, _ = strings.Cut(host, ".")
	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	switch name {
	case "serve":
		listen := flags.String("listen", "127.0.0.1:8787", "address to listen on")
		app := flags.String("app-id", os.Getenv("MUDEDIT_RELAY_APP_ID"), "TEAM.bundle.id of an app signed for this domain")
		hash := flags.String("token-hash", os.Getenv("MUDEDIT_RELAY_TOKEN_HASH"), "as printed by setup")
		flags.Parse(args)
		return serve(ctx, *listen, *hash, *app)

	case "setup":
		machine := flags.String("name", host, "this machine's name")
		force := flags.Bool("force", false, "replace the present secret")
		flags.Parse(args)
		if _, err := os.Stat(filepath.Join(folder(), "relay.json")); err == nil && !*force {
			return errors.New("already set up; -force replaces the secret, and every machine has to join again")
		}
		secret := make([]byte, 32)
		rand.Read(secret)
		return configure(flags.Arg(0), base64.RawURLEncoding.EncodeToString(secret), *machine)

	case "join":
		machine := flags.String("name", host, "this machine's name")
		flags.Parse(args)
		// Not an argument: it would stay in the shell's history.
		fmt.Fprint(os.Stderr, "Code: ")
		var code string
		fmt.Scanln(&code)
		secret, server, ok := strings.Cut(code, "@")
		if !ok {
			return errors.New("that isn't a code printed by the code command")
		}
		return configure(server, secret, *machine)

	case "code":
		c, _, err := loadConfig()
		if err != nil {
			return err
		}
		fmt.Fprintln(os.Stderr, "Whoever has this code can read and change the shared files:")
		fmt.Printf("%s@%s\n", c.Secret, c.Server)
		return nil

	case "agent":
		c, k, err := loadConfig()
		if err != nil {
			return err
		}
		log.Printf("answering as %s through %s", c.Machine, c.Server)
		newAgent(c, k).run(ctx)
		return nil

	case "install":
		if _, _, err := loadConfig(); err != nil {
			return err
		}
		return install()

	case "share":
		c, _, err := loadConfig()
		if err != nil {
			return err
		}
		if len(args) == 0 {
			return errors.New("share which file?")
		}
		for _, path := range args {
			id, full, err := share(path)
			if err != nil {
				return fmt.Errorf("%s: %w", path, err)
			}
			fmt.Println(link(c, id, full))
		}
		return nil

	case "unshare":
		return unshare(args)

	case "shares":
		shares, err := loadShares()
		for _, path := range shares {
			fmt.Println(path)
		}
		return err
	}
	fmt.Fprint(os.Stderr, usage)
	return fmt.Errorf("unknown command %q", name)
}

func serve(ctx context.Context, listen, hash, app string) error {
	sum, err := hex.DecodeString(hash)
	if err != nil || len(sum) != sha256.Size {
		return errors.New("-token-hash is missing or malformed")
	}
	s := &http.Server{
		Addr: listen, Handler: newServer(sum).handler(app),
		ReadHeaderTimeout: 10 * time.Second,
		IdleTimeout:       2 * time.Minute,
		MaxHeaderBytes:    16 << 10,
	}
	go func() { <-ctx.Done(); s.Close() }()
	log.Print("listening on ", listen)
	if err := s.ListenAndServe(); !errors.Is(err, http.ErrServerClosed) {
		return err
	}
	return nil
}

// link percent-encodes all but plain characters in the name, so that nothing in
// it ends the link early wherever it is shown.
func link(c config, id, path string) string {
	name := url.QueryEscape(filepath.Base(path))
	name = strings.ReplaceAll(name, "+", "%20")
	return c.Server + "/o#" + c.Machine + "/" + id + "/" + name
}

func unshare(paths []string) error {
	for _, path := range paths {
		full, err := filepath.Abs(path)
		if err != nil {
			return err
		}
		if real, err := filepath.EvalSymlinks(full); err == nil {
			full = real
		}
		if err := withShares(func(shares map[string]string) {
			for id, p := range shares {
				if p == full {
					delete(shares, id)
				}
			}
		}); err != nil {
			return err
		}
	}
	return nil
}

func configure(server, secret, machine string) error {
	u, err := url.Parse(server)
	if err != nil {
		return err
	}
	local := u.Hostname() == "127.0.0.1" || u.Hostname() == "localhost"
	if u.Host == "" || u.Scheme != "https" && !(u.Scheme == "http" && local) {
		return errors.New("the server's address must start with https://")
	}
	if !namePattern.MatchString(machine) {
		return fmt.Errorf("%q can't be a machine name; give one with -name", machine)
	}
	raw, err := base64.RawURLEncoding.DecodeString(secret)
	if err != nil {
		return errors.New("the code is damaged")
	}
	k, err := derive(raw)
	if err != nil {
		return errors.New("the code is incomplete")
	}
	c := config{Server: u.Scheme + "://" + u.Host, Secret: secret, Machine: machine}
	if err := saveJSON("relay.json", c); err != nil {
		return err
	}
	fmt.Printf("%s is set up.\nFor the server: -token-hash %x\n", machine, sha256.Sum256([]byte(k.token)))
	return nil
}
