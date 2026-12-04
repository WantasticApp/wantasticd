package main

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"flag"
	"fmt"
	"log"
	"net"
	"net/url"
	"os"
	"os/signal"
	"path/filepath"
	"runtime"
	"strconv"
	"strings"
	"sync"
	"syscall"
	"time"
	"wantastic-agent/internal/accounts"
	"wantastic-agent/internal/auth"
	"wantastic-agent/internal/config"
	platformdns "wantastic-agent/internal/platform/dns"
	"wantastic-agent/internal/platform/firewall"
	"wantastic-agent/internal/update"

	"wantastic-agent/internal/agent"
	"wantastic-agent/pkg/runner"
	"wantastic-agent/pkg/version"

	"github.com/mdp/qrterminal/v3"
	"golang.org/x/crypto/curve25519"
)

func main() {
	enableVirtualTerminal()
	if len(os.Args) < 2 {
		printUsage()
		os.Exit(1)
	}
	if os.Args[1] == "--wait-claim" || os.Args[1] == "-wc" {
		os.Args = append([]string{os.Args[0], "connect"}, os.Args[1:]...)
	}

	switch os.Args[1] {
	case "genkey":
		handleGenKey()
	case "login":
		handleLogin()
	case "connect":
		handleConnect()
	case "status":
		handleStatus()
	case "peers":
		handlePeers()
	case "ping":
		handlePing()
	case "up", "down":
		os.Exit(runUpDown(os.Args[1], os.Stdout))
	case "exit-node", "jumpto", "comeback":
		os.Exit(runExitCommand(os.Args[1], os.Args[2:], os.Stdout))
	case "tray":
		releaseOwnConsole()
		handleTray()
	case "account", "accounts":
		os.Exit(runAccountCommand(os.Args[2:], os.Stdout))
	case "service":
		os.Exit(runServiceCommand(os.Args[2:]))
	case "uninstall":
		os.Exit(runUninstall(os.Args[2:]))
	case "open-login":
		// Internal: the Windows setup's finish page.
		os.Exit(runOpenLogin(os.Stdout))
	case "migrate":
		os.Exit(runMigrate(os.Args[2:], os.Stdout))
	case "update":
		handleUpdate()
	case "update-finish":
		// Internal: Windows restart helper started by a self-update.
		os.Exit(update.Finish(os.Args[2:]))
	case "version":
		printVersion()
	default:
		if s := suggestCommand(os.Args[1]); s != "" {
			fmt.Fprintf(os.Stderr, "Unknown command %q. Did you mean %q?\n", os.Args[1], s)
		} else {
			fmt.Fprintf(os.Stderr, "Unknown command %q.\n\n", os.Args[1])
			printUsage()
		}
		os.Exit(1)
	}
}

var userCommands = []string{"genkey", "login", "connect", "status", "up", "down", "peers", "ping", "exit-node", "jumpto", "comeback", "account", "tray", "service", "uninstall", "update", "version"}

// suggestCommand returns the command within two typos of name, if any.
func suggestCommand(name string) string {
	best, bestDist := "", 3
	for _, c := range userCommands {
		if d := editDistance(strings.ToLower(name), c); d < bestDist {
			best, bestDist = c, d
		}
	}
	return best
}

func editDistance(a, b string) int {
	prev := make([]int, len(b)+1)
	for j := range prev {
		prev[j] = j
	}
	for i := 1; i <= len(a); i++ {
		cur := make([]int, len(b)+1)
		cur[0] = i
		for j := 1; j <= len(b); j++ {
			cost := 1
			if a[i-1] == b[j-1] {
				cost = 0
			}
			cur[j] = min(prev[j]+1, cur[j-1]+1, prev[j-1]+cost)
		}
		prev = cur
	}
	return prev[len(b)]
}

type claimKeyFile struct {
	PrivateKey string `json:"private_key"`
	PublicKey  string `json:"public_key"`
	ServerURL  string `json:"server_url"`
	ClaimURL   string `json:"claim_url"`
	CreatedAt  string `json:"created_at"`
}

type autoUpdateFlags struct {
	autoUpdate   *bool
	noAutoUpdate *bool
}

// optionalBoolFlag distinguishes an omitted flag from an explicit false so a
// normal reconnect preserves the value stored in JSON configuration.
type optionalBoolFlag struct {
	set   bool
	value bool
}

func (f *optionalBoolFlag) String() string {
	if f == nil {
		return "false"
	}
	return fmt.Sprintf("%t", f.value)
}

func (f *optionalBoolFlag) Set(value string) error {
	parsed, err := strconv.ParseBool(value)
	if err != nil {
		return err
	}
	f.set = true
	f.value = parsed
	return nil
}

func (f *optionalBoolFlag) IsBoolFlag() bool { return true }

func registerLocalAccessFlag(fs *flag.FlagSet) *optionalBoolFlag {
	result := &optionalBoolFlag{}
	fs.Var(result, "allow-local-access", "Expose this device's directly connected private IPv4 LANs to its tenant")
	return result
}

func (f *optionalBoolFlag) apply(cfg *config.Config) {
	if f != nil && f.set {
		cfg.AllowLocalAccess = f.value
	}
}

func registerAutoUpdateFlags(fs *flag.FlagSet, enableHelp, disableHelp string) autoUpdateFlags {
	return autoUpdateFlags{
		autoUpdate:   fs.Bool("auto-update", true, enableHelp),
		noAutoUpdate: fs.Bool("no-auto-update", false, disableHelp),
	}
}

func (f autoUpdateFlags) Enabled() bool {
	if f.noAutoUpdate != nil && *f.noAutoUpdate {
		return false
	}
	if f.autoUpdate == nil {
		return true
	}
	return *f.autoUpdate
}

func handleGenKey() {
	genCmd := flag.NewFlagSet("genkey", flag.ExitOnError)
	outPath := genCmd.String("out", defaultClaimKeyPath(), "Path to save/reuse the device claim key JSON")
	configPath := genCmd.String("config", auth.DefaultConfigPath(), "Path to save claimed configuration")
	serverURL := genCmd.String("server-url", "", "Wantastic server URL/domain used in the claim QR")
	server := genCmd.String("server", "", "Wantastic server domain shorthand for --server-url")
	portalURL := genCmd.String("portal-url", "", "Deprecated alias for --server-url")
	force := genCmd.Bool("force", false, "Generate a new key even if --out already exists")
	printQR := genCmd.Bool("qr", true, "Print a terminal QR code for the claim URL")
	showPrivate := genCmd.Bool("show-private", false, "Print the private key to stdout")
	noWait := genCmd.Bool("no-wait", false, "Generate the key and exit without waiting for claim")
	claimPoll := genCmd.Duration("claim-poll", 10*time.Second, "How often to poll for claim completion when websocket wait is unavailable")
	verbose := genCmd.Bool("v", false, "Enable verbose logging and debug output after claim")
	autoUpdateFlags := registerAutoUpdateFlags(genCmd, "Enable automatic self-updates after claim (default on)", "Disable automatic self-updates after claim")
	localAccess := registerLocalAccessFlag(genCmd)
	useTray := runtime.GOOS == "windows" || runtime.GOOS == "darwin"
	flagTray := genCmd.Bool("tray", useTray, "Enable system tray GUI after claim")
	genCmd.Parse(os.Args[2:])
	useTray = *flagTray
	autoUpdate := autoUpdateFlags.Enabled()

	claimServerURL := resolveClaimServerURL(*serverURL, *server, *portalURL)
	keyFile, reused, err := loadOrCreateClaimKey(*outPath, claimServerURL, *force)
	if err != nil {
		log.Fatalf("genkey failed: %v", err)
	}

	if reused {
		fmt.Printf("Reused existing device claim key: %s\n", *outPath)
	} else {
		fmt.Printf("Generated device claim key: %s\n", *outPath)
	}
	fmt.Printf("Public key: %s\n", keyFile.PublicKey)
	fmt.Printf("Server URL: %s\n", keyFile.ServerURL)
	fmt.Printf("Claim URL: %s\n", keyFile.ClaimURL)
	if *showPrivate {
		fmt.Printf("Private key: %s\n", keyFile.PrivateKey)
	}
	if *printQR {
		fmt.Println()
		qrterminal.GenerateWithConfig(keyFile.ClaimURL, qrterminal.Config{
			Level:      qrterminal.L,
			Writer:     os.Stdout,
			HalfBlocks: true,
		})
	}
	if *noWait {
		return
	}

	tunName := autoTUNName()
	log.Println("Waiting for claim. Press Ctrl+C to stop.")
	runner.RunServiceHook(func(ctx context.Context) {
		runWaitClaim(ctx, *outPath, *configPath, claimServerURL, *claimPoll, *verbose, autoUpdate, tunName, useTray, localAccess)
	})
}

func defaultClaimKeyPath() string {
	return auth.PersistentFilePath("device-claim-key.json")
}

func loadOrCreateClaimKey(path, portalBaseURL string, force bool) (*claimKeyFile, bool, error) {
	if !force {
		if data, err := os.ReadFile(path); err == nil {
			var existing claimKeyFile
			if err := json.Unmarshal(data, &existing); err != nil {
				return nil, false, fmt.Errorf("parse existing key file: %w", err)
			}
			if existing.PrivateKey == "" || existing.PublicKey == "" {
				return nil, false, fmt.Errorf("existing key file missing private_key or public_key")
			}
			existing.ServerURL = normalizeClaimServerURL(portalBaseURL)
			existing.ClaimURL = buildClaimURL(portalBaseURL, existing.PublicKey)
			if err := writeClaimKeyFile(path, &existing); err != nil {
				return nil, false, fmt.Errorf("update existing key file: %w", err)
			}
			if err := auth.PersistPublicKey(existing.PublicKey); err != nil {
				log.Printf("Warning: could not persist public key copy: %v", err)
			}
			return &existing, true, nil
		} else if !os.IsNotExist(err) {
			return nil, false, fmt.Errorf("read key file: %w", err)
		}
	}

	privateKey, publicKey, err := generateWireGuardKeyPair()
	if err != nil {
		return nil, false, err
	}
	keyFile := &claimKeyFile{
		PrivateKey: privateKey,
		PublicKey:  publicKey,
		ServerURL:  normalizeClaimServerURL(portalBaseURL),
		ClaimURL:   buildClaimURL(portalBaseURL, publicKey),
		CreatedAt:  time.Now().UTC().Format(time.RFC3339),
	}
	if err := writeClaimKeyFile(path, keyFile); err != nil {
		return nil, false, err
	}
	if err := auth.PersistPublicKey(publicKey); err != nil {
		log.Printf("Warning: could not persist public key copy: %v", err)
	}
	return keyFile, false, nil
}

func generateWireGuardKeyPair() (string, string, error) {
	privateBytes := make([]byte, 32)
	if _, err := rand.Read(privateBytes); err != nil {
		return "", "", fmt.Errorf("generate private key: %w", err)
	}
	privateBytes[0] &= 248
	privateBytes[31] = (privateBytes[31] & 127) | 64

	publicBytes, err := curve25519.X25519(privateBytes, curve25519.Basepoint)
	if err != nil {
		return "", "", fmt.Errorf("derive public key: %w", err)
	}
	return base64.StdEncoding.EncodeToString(privateBytes), base64.StdEncoding.EncodeToString(publicBytes), nil
}

func buildClaimURL(portalBaseURL, publicKey string) string {
	host, _ := osHostname()
	return auth.BuildClaimURL(portalBaseURL, publicKey, host)
}

// osHostname is os.Hostname, replaceable in tests.
var osHostname = os.Hostname

// claimHostname is the device hostname for the claim link (see
// auth.ClaimHostname).
func claimHostname(hostname func() (string, error)) string {
	host, err := hostname()
	if err != nil {
		return ""
	}
	return auth.ClaimHostname(host)
}

func resolveClaimServerURL(serverURL, server, portalURL string) string {
	for _, value := range []string{serverURL, server, portalURL} {
		if strings.TrimSpace(value) != "" {
			return normalizeClaimServerURL(value)
		}
	}
	return "https://" + auth.DefaultOAuth2Domain
}

func normalizeClaimServerURL(portalBaseURL string) string {
	return auth.NormalizeServerURL(portalBaseURL)
}

func writeClaimKeyFile(path string, keyFile *claimKeyFile) error {
	data, err := json.MarshalIndent(keyFile, "", "  ")
	if err != nil {
		return fmt.Errorf("marshal key file: %w", err)
	}
	if err := auth.EnsureParentDir(path, 0o700); err != nil {
		return fmt.Errorf("create key directory: %w", err)
	}
	if err := os.WriteFile(path, data, 0600); err != nil {
		return fmt.Errorf("write key file: %w", err)
	}
	if err := os.Chmod(path, 0600); err != nil {
		return fmt.Errorf("secure key file permissions: %w", err)
	}
	return nil
}

func loadClaimKeyFile(path string) (*claimKeyFile, error) {
	data, err := os.ReadFile(path)
	if err != nil {
		return nil, fmt.Errorf("read key file: %w", err)
	}
	var keyFile claimKeyFile
	if err := json.Unmarshal(data, &keyFile); err != nil {
		return nil, fmt.Errorf("parse key file: %w", err)
	}
	if strings.TrimSpace(keyFile.PrivateKey) == "" || strings.TrimSpace(keyFile.PublicKey) == "" {
		return nil, fmt.Errorf("key file missing private_key or public_key")
	}
	return &keyFile, nil
}

func ensureConfigDir(path string) error {
	return auth.EnsureParentDir(path, 0o700)
}

func handleLogin() {
	loginCmd := flag.NewFlagSet("login", flag.ExitOnError)
	token := loginCmd.String("token", "", "Direct access token (skips browser auth)")
	portalURL := loginCmd.String("portal-url", "https://"+auth.DefaultOAuth2Domain, "Portal base URL")
	server := loginCmd.String("server", "", "Server hostname (shorthand for --portal-url https://HOST)")
	dev := loginCmd.Bool("dev", false, "Use local dev portal (https://"+auth.DefaultOAuth2DevDomain+")")
	autoUpdateFlags := registerAutoUpdateFlags(loginCmd, "Enable automatic self-updates after login (default on)", "Disable automatic self-updates after login")
	localAccess := registerLocalAccessFlag(loginCmd)
	noConnect := loginCmd.Bool("no-connect", false, "Save the configuration and exit without connecting (installers start the service instead)")
	loginCmd.Parse(os.Args[2:])
	autoUpdate := autoUpdateFlags.Enabled()

	// --server sets portal URL and disables TLS verification (local/dev servers
	// use self-signed certs or IP addresses without SANs).
	if *server != "" {
		*portalURL = "https://" + *server
		auth.SetInsecureSkipVerify()
	}

	if *dev {
		if *server == "" {
			*portalURL = "https://" + auth.DefaultOAuth2DevDomain
		}
		auth.SetInsecureSkipVerify()
	}

	ctx, cancel := context.WithTimeout(context.Background(), 15*time.Minute)
	defer cancel()

	var cfg *config.Config
	var err error
	if *token != "" {
		cfg, err = config.LoadFromToken(ctx, *portalURL, *token)
	} else {
		cfg, err = config.LoadFromDeviceFlow(ctx, *portalURL)
	}
	if err != nil {
		log.Fatalf("Login failed: %v", err)
	}

	// Log key config details so we can diagnose connection issues
	log.Printf("Login successful: endpoint=%s:%d, address=%v",
		cfg.Server.Endpoint, cfg.Server.Port, cfg.Interface.Addresses)
	cfg.AutoUpdate = autoUpdate
	localAccess.apply(cfg)

	configPath := auth.DefaultConfigPath()
	if err := ensureConfigDir(configPath); err != nil {
		log.Fatalf("Failed to prepare config path: %v", err)
	}

	if err := cfg.SaveToFile(configPath); err != nil {
		log.Fatalf("Failed to save configuration: %v", err)
	}
	log.Println("Configuration saved to", configPath)
	if *noConnect {
		return
	}

	// Auto-connect after successful login.
	// On headless/embedded devices (OpenWrt), login is typically the only
	// interactive step — the user expects the tunnel to come up immediately.
	log.Println("Starting connection...")

	platformdns.EnsureBootstrap(ctx)
	cfg.Interface.TUNMode = true
	cfg.Interface.TUNName = autoTUNName()

	runner.RunServiceHook(func(ctx context.Context) {
		runAgent(ctx, configPath, false, autoUpdate, cfg.Interface.TUNName, false, localAccess)
	})
}

func runAgentWithConfig(cfg *config.Config) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	agt, err := startAgentWithRetry(ctx, cfg)
	if err != nil {
		log.Fatalf("Failed to start agent: %v", err)
	}

	log.Printf("Wantastic agent started successfully in TUN mode")

	select {
	case <-sigCh:
		log.Println("Received shutdown signal")
	case <-ctx.Done():
		log.Println("Context cancelled")
	}

	if err := agt.Stop(); err != nil {
		log.Fatalf("Failed to stop agent: %v", err)
	}

	log.Println("Agent stopped successfully")
}

func handleConnect() {
	connectCmd := flag.NewFlagSet("connect", flag.ExitOnError)
	configPath := connectCmd.String("config", "", "Path to configuration file")
	claimKeyPath := connectCmd.String("claim-key", defaultClaimKeyPath(), "Path to device claim key JSON")
	serverURL := connectCmd.String("server-url", "", "Wantastic server URL/domain used while waiting for claim")
	server := connectCmd.String("server", "", "Wantastic server domain shorthand for --server-url")
	portalURL := connectCmd.String("portal-url", "", "Deprecated alias for --server-url")
	waitClaim := connectCmd.Bool("wait-claim", false, "Wait until the factory claim public key is claimed, then connect")
	waitClaimShort := connectCmd.Bool("wc", false, "Alias for --wait-claim")
	claimPoll := connectCmd.Duration("claim-poll", 10*time.Second, "How often to poll for claim completion")
	verbose := connectCmd.Bool("v", false, "Enable verbose logging and debug output")
	autoUpdateFlags := registerAutoUpdateFlags(connectCmd, "Enable automatic self-updates (default on)", "Disable automatic self-updates")
	localAccess := registerLocalAccessFlag(connectCmd)

	useTray := false
	if runtime.GOOS == "windows" || runtime.GOOS == "darwin" {
		useTray = true // Always start the systray component simultaneously on Desktop OSs
	}

	// Still parse flags in case the user explicitly sets --tray=false or --tray=true
	flagTray := connectCmd.Bool("tray", useTray, "Enable system tray GUI")
	connectCmd.Parse(os.Args[2:])

	useTray = *flagTray
	autoUpdate := autoUpdateFlags.Enabled()
	if *waitClaimShort {
		*waitClaim = true
	}

	// Auto-determine TUN name based on platform
	tunName := autoTUNName()

	if *configPath == "" {
		// If positional argument provided, use it as config path
		if connectCmd.NArg() > 0 {
			*configPath = connectCmd.Arg(0)
		} else {
			candidates := auth.ConfigPathCandidates()
			*configPath = candidates[0] // default if none found
			for _, p := range candidates {
				if _, err := os.Stat(p); err == nil {
					*configPath = p
					break
				}
			}
		}
	}
	if err := configPresent(*configPath); err != nil {
		if os.IsNotExist(err) && !claimKeyExists(*claimKeyPath) && desktopOS() {
			// A desktop that is not signed in yet waits for its claim; the
			// tray's Log in opens the claim link (no login code).
			if _, _, keyErr := loadOrCreateClaimKey(*claimKeyPath, resolveClaimServerURL(*serverURL, *server, *portalURL), false); keyErr != nil {
				log.Printf("Could not create a claim key at %s: %v", *claimKeyPath, keyErr)
			} else {
				log.Printf("No login yet; created claim key %s", *claimKeyPath)
			}
		}
		if os.IsNotExist(err) && claimKeyExists(*claimKeyPath) {
			log.Printf("Config not found at %s; waiting for claim using %s", *configPath, *claimKeyPath)
			*waitClaim = true
		} else if os.IsNotExist(err) && !*waitClaim {
			log.Fatalf("Config not found at %s. Run `wantasticd genkey --out %s` to create a claim key and wait for claim, or pass --wait-claim with an existing key.", *configPath, *claimKeyPath)
		}
	}

	runner.RunServiceHook(func(ctx context.Context) {
		if *waitClaim {
			runWaitClaim(ctx, *claimKeyPath, *configPath, resolveClaimServerURL(*serverURL, *server, *portalURL), *claimPoll, *verbose, autoUpdate, tunName, useTray, localAccess)
			return
		}
		runAgent(ctx, *configPath, *verbose, autoUpdate, tunName, useTray, localAccess)
	})
}

// configPresent is os.Stat for the config, except that an empty file (the
// installer leaves one when login is skipped) counts as missing: the device
// is not signed in yet.
func configPresent(path string) error {
	info, err := os.Stat(path)
	if err != nil {
		return err
	}
	if !info.IsDir() && info.Size() < 4096 {
		if data, rerr := os.ReadFile(path); rerr == nil && len(bytes.TrimSpace(data)) == 0 {
			return &os.PathError{Op: "read", Path: path, Err: os.ErrNotExist}
		}
	}
	return nil
}

// desktopOS is true where a person signs in from the tray.
func desktopOS() bool { return runtime.GOOS == "windows" || runtime.GOOS == "darwin" }

func claimKeyExists(path string) bool {
	if strings.TrimSpace(path) == "" {
		return false
	}
	info, err := os.Stat(path)
	return err == nil && !info.IsDir()
}

func runWaitClaim(parentCtx context.Context, claimKeyPath, configPath, serverURL string, pollInterval time.Duration, verbose bool, autoUpdate bool, tunName string, useTray bool, localAccess *optionalBoolFlag) {
	if pollInterval <= 0 {
		pollInterval = 10 * time.Second
	}
	keyFile, err := loadClaimKeyFile(claimKeyPath)
	if err != nil {
		log.Fatalf("Failed to load claim key: %v", err)
	}
	if serverURL == "" {
		serverURL = keyFile.ServerURL
	}
	serverURL = resolveClaimServerURL(serverURL, "", "")
	claimHost := ""
	if parsed, parseErr := url.Parse(serverURL); parseErr == nil {
		claimHost = parsed.Hostname()
	}
	log.Printf("Waiting for Wantastic device claim: public_key=%s server=%s", keyFile.PublicKey, serverURL)
	claimURL := buildClaimURL(serverURL, keyFile.PublicKey)
	log.Printf("Claim URL: %s", claimURL)
	stopClaimAPI := func() {}
	startClaimAPI := func() {
		if desktopOS() {
			stopClaimAPI = agent.StartClaimAPI(agent.ClaimStatus{URL: claimURL, PublicKey: keyFile.PublicKey})
		}
	}
	startClaimAPI()
	defer func() { stopClaimAPI() }()
	// The agent serves the local API once claimed; free the port first.
	apply := func(claim *auth.ClaimConfig) bool {
		stopClaimAPI()
		stopClaimAPI = func() {}
		if applyClaimedConfig(parentCtx, configPath, serverURL, keyFile, claim, verbose, autoUpdate, tunName, useTray, localAccess) {
			return true
		}
		startClaimAPI()
		return false
	}
	runner.MarkServiceReady() // nothing to connect until the claim; the service is up

	hashedDeviceID, err := auth.HashedDeviceID()
	if err != nil {
		log.Fatalf("Failed to get device id: %v", err)
	}

	ticker := time.NewTicker(pollInterval)
	defer ticker.Stop()
	for {
		platformdns.EnsureBootstrapHost(parentCtx, claimHost)
		claim, waitErr := auth.WaitClaimConfig(parentCtx, serverURL, hashedDeviceID, keyFile.PublicKey)
		if waitErr == nil && claim != nil && claim.Claimed {
			if apply(claim) {
				return
			}
		} else if waitErr != nil && parentCtx.Err() == nil {
			log.Printf("Claim websocket unavailable, falling back to signed polling: %v", waitErr)
		}

		pollCtx, cancel := context.WithTimeout(parentCtx, 30*time.Second)
		claim, fetchErr := auth.FetchClaimConfig(pollCtx, serverURL, hashedDeviceID, keyFile.PublicKey)
		cancel()
		if fetchErr == nil && claim != nil && claim.Claimed {
			if apply(claim) {
				return
			}
		} else if fetchErr != nil && parentCtx.Err() == nil {
			log.Printf("Claim polling not ready: %v", fetchErr)
		} else if parentCtx.Err() == nil {
			log.Printf("Claim not ready yet")
		}

		select {
		case <-parentCtx.Done():
			log.Println("Stopped waiting for claim")
			return
		case <-ticker.C:
		}
	}
}

func applyClaimedConfig(parentCtx context.Context, configPath, serverURL string, keyFile *claimKeyFile, claim *auth.ClaimConfig, verbose bool, autoUpdate bool, tunName string, useTray bool, localAccess *optionalBoolFlag) bool {
	cfg, cfgErr := config.LoadFromClaimConfig(serverURL, keyFile.PrivateKey, keyFile.PublicKey, claim)
	if cfgErr != nil {
		log.Printf("Claim found but config is not ready: %v", cfgErr)
		return false
	}
	cfg.Interface.TUNMode = true
	cfg.Interface.TUNName = tunName
	if verbose || os.Getenv("DEBUG_LEVEL") == "debug" {
		cfg.Verbose = true
	}
	cfg.AutoUpdate = autoUpdate
	localAccess.apply(cfg)
	if err := ensureConfigDir(configPath); err != nil {
		log.Fatalf("Failed to prepare config path: %v", err)
	}
	if err := cfg.SaveToFile(configPath); err != nil {
		log.Fatalf("Failed to save claimed configuration: %v", err)
	}
	log.Printf("Device claimed. Configuration saved to %s", configPath)
	runAgent(parentCtx, configPath, verbose, autoUpdate, tunName, useTray, localAccess)
	return true
}

func runAgent(parentCtx context.Context, configPath string, verbose bool, autoUpdate bool, tunName string, useTray bool, localAccess *optionalBoolFlag) {
	ctx, cancel := context.WithCancel(parentCtx)
	defer cancel()

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	cfg, err := config.LoadFromFile(configPath)
	if err != nil {
		log.Fatalf("Failed to load configuration: %v", err)
	}

	if verbose || os.Getenv("DEBUG_LEVEL") == "debug" {
		cfg.Verbose = true
	}

	cfg.AutoUpdate = autoUpdate
	localAccess.apply(cfg)
	if localAccess != nil && localAccess.set {
		if err := cfg.Save(); err != nil {
			log.Printf("Warning: could not persist --allow-local-access setting: %v", err)
		}
	}

	// macOS: the native app may own this device's WireGuard key now (one
	// key, one live tunnel). The daemon then stays up without a tunnel, or,
	// when a rolled-back handover clears, goes on with a normal start.
	if hold := setupMigration(); hold != nil {
		runner.MarkServiceReady()
		go func() {
			select {
			case <-sigCh:
				cancel()
			case <-ctx.Done():
			}
		}()
		if !holdTunnel(ctx, hold) {
			return
		}
	}

	// Ensure bootstrap DNS resolution is sane before connecting. The platform
	// DNS package avoids direct resolver-file writes unless that is safe.
	platformdns.EnsureBootstrap(ctx)

	// Enforce TUN mode config natively
	cfg.Interface.TUNMode = true
	cfg.Interface.TUNName = tunName

	agt, err := startAgentWithRetry(ctx, cfg)
	if err != nil {
		log.Fatalf("Failed to start agent: %v", err)
	}

	log.Printf("Wantastic agent started successfully")
	runner.MarkServiceReady()
	log.Printf("Mode: System TUN (%s)", cfg.Interface.TUNName)
	if !useTray {
		// The service itself never shows a tray; make sure the per-user
		// menu-bar app is installed (macOS installs from older releases).
		runner.EnsureTrayAgent()
	}

	go func() {
		select {
		case <-sigCh:
			log.Println("Received shutdown signal (Interrupt)")
			cancel()
		case <-ctx.Done():
		}
	}()

	// Account switches restart the agent in place on the other account's
	// configuration; agtMu guards agt against the final Stop below.
	var agtMu sync.Mutex
	go func() {
		for {
			select {
			case <-ctx.Done():
				return
			case id := <-agent.AccountSwitches():
				agtMu.Lock()
				agt = switchAccount(ctx, agt, configPath, id, func(next *config.Config) {
					if verbose || os.Getenv("DEBUG_LEVEL") == "debug" {
						next.Verbose = true
					}
					next.AutoUpdate = autoUpdate
					localAccess.apply(next)
					next.Interface.TUNMode = true
					next.Interface.TUNName = tunName
				})
				agtMu.Unlock()
			}
		}
	}()

	if useTray {
		log.Println("Starting system tray client...")
		// systray.Run MUST block the main thread on macOS
		runner.RunSystray(ctx, cancel)
	} else {
		<-ctx.Done()
	}

	agtMu.Lock()
	defer agtMu.Unlock()
	if err := agt.Stop(); err != nil {
		log.Fatalf("Failed to stop agent: %v", err)
	}
	log.Println("Agent stopped successfully")
}

// switchAccount stops cur, makes account id the active configuration and
// starts on it. When the other account cannot start, the previous one is
// made active and started again, so a bad switch never leaves the device
// offline. It returns the agent now running.
func switchAccount(ctx context.Context, cur *agent.Agent, configPath, id string, prepare func(*config.Config)) *agent.Agent {
	store := accounts.Open(configPath)
	previous := ""
	if list, err := store.List(); err == nil {
		for _, a := range list {
			if a.Active {
				previous = a.ID
			}
		}
	}
	log.Printf("Accounts: switching to %s", id)
	if err := cur.Stop(); err != nil {
		log.Printf("Accounts: stop before switching: %v", err)
	}
	start := func() (*agent.Agent, error) {
		cfg, err := config.LoadFromFile(configPath)
		if err != nil {
			return nil, err
		}
		prepare(cfg)
		return startAgentWithRetry(ctx, cfg)
	}
	if _, err := store.Use(id); err != nil {
		log.Printf("Accounts: switch to %s: %v", id, err)
	} else if next, err := start(); err == nil {
		log.Printf("Accounts: now connected with account %s", id)
		return next
	} else {
		log.Printf("Accounts: account %s did not start (%v); going back to %s", id, err, previous)
		if previous != "" {
			if _, err := store.Use(previous); err != nil {
				log.Printf("Accounts: restore %s: %v", previous, err)
			}
		}
	}
	next, err := start()
	if err != nil {
		log.Fatalf("Failed to start agent after an account switch: %v", err)
	}
	return next
}

func printVersion() {
	fmt.Printf("wantasticd version %s\n", version.Version)
	fmt.Printf("commit: %s\n", version.Commit)
	fmt.Printf("build date: %s\n", version.BuildDate)
}

func handleTray() {
	if runner.TrayAlreadyRunning() {
		log.Println("The tray app is already running")
		return
	}
	log.Println("Starting Wantastic system tray client...")
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	sigCh := make(chan os.Signal, 1)
	signal.Notify(sigCh, syscall.SIGINT, syscall.SIGTERM)

	go func() {
		select {
		case <-sigCh:
			log.Println("Received shutdown signal (Interrupt)")
			cancel()
		case <-ctx.Done():
		}
	}()

	// systray.Run MUST block the main thread on macOS
	runner.RunSystray(ctx, cancel)
	log.Println("Tray app exiting")
}

func handleStatus() {
	os.Exit(runStatus(os.Args[2:], os.Stdout))
}

func handleUpdate() {
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Minute)
	defer cancel()

	mgr := update.NewManager(version.Version)
	mgr.Output = os.Stdout
	latest, err := mgr.FetchLatestVersion(ctx)
	if err != nil {
		log.Fatalf("Failed to fetch latest version: %v", err)
	}

	shouldUpdate, err := mgr.ShouldUpdate(latest)
	if err != nil {
		log.Fatalf("Invalid update version: %v", err)
	}
	if !shouldUpdate {
		fmt.Printf("No newer release available: current=%s offered=%s\n", version.Version, latest)
		return
	}

	execPath, err := os.Executable()
	if err != nil {
		log.Fatalf("Failed to determine executable path: %v", err)
	}
	// Replace the real file, not a symlink pointing at it.
	if resolved, err := filepath.EvalSymlinks(execPath); err == nil {
		execPath = resolved
	}
	if err := ensureUpdatePrivileges(execPath); err != nil {
		log.Fatalf("Update failed: %v", err)
	}
	fmt.Printf("Updating from %s to %s...\n", version.Version, latest)
	if err := mgr.RunUpdateScript(ctx, latest, execPath); err != nil {
		log.Fatalf("Update failed: %v", err)
	}
}

func handlePeers() {
	os.Exit(runPeers(os.Args[2:], os.Stdout))
}

func handlePing() {
	os.Exit(runPing(os.Args[2:], os.Stdout))
}

func printUsage() {
	fmt.Fprintf(os.Stderr, "Usage: %s <command> [arguments]\n", os.Args[0])
	fmt.Fprintln(os.Stderr, "\nAvailable commands:")
	fmt.Fprintln(os.Stderr, "  genkey     Generate a fixed device claim key and QR URL")
	fmt.Fprintln(os.Stderr, "  login      Authenticate and configure client")
	fmt.Fprintln(os.Stderr, "  connect    Connect using a configuration file")
	fmt.Fprintln(os.Stderr, "  status     Show tunnel state, addresses, traffic and peer counts (--json)")
	fmt.Fprintln(os.Stderr, "  up         Reconnect the tunnel after down")
	fmt.Fprintln(os.Stderr, "  down       Disconnect the tunnel; the daemon keeps running")
	fmt.Fprintln(os.Stderr, "  peers      List peers with path, endpoint, handshake and traffic (--ping, --json)")
	fmt.Fprintln(os.Stderr, "  ping       Ping peers over the tunnel: ping [-c N] [-i 250ms] [-W 1s] [target...]")
	fmt.Fprintln(os.Stderr, "  exit-node  Let peers use this device as their exit node: exit-node on|off|status")
	fmt.Fprintln(os.Stderr, "  jumpto     Send all internet traffic through a peer: jumpto <peer-vpn-ip>")
	fmt.Fprintln(os.Stderr, "  comeback   Stop using an exit node and restore normal routing")
	fmt.Fprintln(os.Stderr, "  account    Accounts on this device: list | add | use | rename | remove")
	fmt.Fprintln(os.Stderr, "  tray       Run the system tray client")
	switch runtime.GOOS {
	case "windows":
		fmt.Fprintln(os.Stderr, "  service    Windows service: install | uninstall | reinstall | start | stop | restart | status")
	case "darwin":
		fmt.Fprintln(os.Stderr, "  service    launchd service: install | uninstall | reinstall | start | stop | restart | status")
	}
	if runtime.GOOS == "windows" || runtime.GOOS == "darwin" {
		fmt.Fprintln(os.Stderr, "  uninstall  Remove the service, tray and app (--purge also removes the login)")
	}
	fmt.Fprintln(os.Stderr, "  update     Self-update to the latest version")
	if runtime.GOOS == "darwin" {
		fmt.Fprintln(os.Stderr, "  migrate    Move to the Wantastic app: migrate --status | --now [--beta] | --abort")
	}
	fmt.Fprintln(os.Stderr, "  version    Show version information")
	fmt.Fprintln(os.Stderr, "\nEnvironment Variables:")
	fmt.Fprintln(os.Stderr, "  WANTASTIC_TUN_NAME=X   Override auto TUN name selection")
}

// autoTUNName returns an automatic TUN interface name based on the platform
func autoTUNName() string {
	// Check if user specified a custom name via environment variable
	if name := os.Getenv("WANTASTIC_TUN_NAME"); name != "" {
		return name
	}

	// Platform-specific defaults
	switch runtime.GOOS {
	case "darwin":
		// On macOS, use "utun" to let the system assign an available number
		return "utun"
	case "linux":
		// On Linux, try to find an available wantasticX interface
		return findAvailableTUNName()
	default:
		return "wantastic0"
	}
}

// findAvailableTUNName finds an available TUN interface name on Linux
func findAvailableTUNName() string {
	for i := 0; i < 100; i++ {
		name := fmt.Sprintf("wantastic%d", i)
		// Check if interface exists by trying to open it
		if !interfaceExists(name) {
			return name
		}
	}
	return "wantastic0"
}

// interfaceExists checks if a network interface exists
func interfaceExists(name string) bool {
	ifaces, err := net.Interfaces()
	if err != nil {
		return false
	}
	for _, iface := range ifaces {
		if iface.Name == name {
			return true
		}
	}
	return false
}

// openFirewall (re)applies the Windows Firewall rules on every start, so they
// follow a changed overlay address and come back if someone removes them.
func openFirewall(cfg *config.Config) {
	if exe, err := os.Executable(); err == nil {
		if err := firewall.AllowApp(exe); err != nil {
			log.Printf("Warning: firewall rule for direct peer connections: %v", err)
		}
	}
	if err := firewall.AllowOverlay(cfg.Interface.Addresses); err != nil {
		log.Printf("Warning: firewall rule for traffic from peers: %v", err)
	}
}

func startAgentWithRetry(ctx context.Context, cfg *config.Config) (*agent.Agent, error) {
	maxRetries := 10
	var lastErr error

	for i := 0; i < maxRetries; i++ {
		if i > 0 {
			log.Printf("Port %d in use, retrying with port %d...", cfg.Interface.ListenPort-1, cfg.Interface.ListenPort)
		}

		agt, err := agent.New(cfg)
		if err != nil {
			return nil, fmt.Errorf("create agent: %w", err)
		}

		if err := agt.Start(ctx); err != nil {
			lastErr = err
			// Check for "address already in use"
			if strings.Contains(err.Error(), "bind: address already in use") || strings.Contains(err.Error(), "address already in use") {
				agt.Stop()
				cfg.Interface.ListenPort++
				continue
			}
			return nil, err
		}

		go openFirewall(cfg)
		return agt, nil
	}

	return nil, fmt.Errorf("failed to start agent after %d attempts: %w", maxRetries, lastErr)
}
