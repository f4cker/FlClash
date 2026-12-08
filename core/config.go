package core

import (
	"errors"
	"maps"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"sync"

	"github.com/metacubex/mihomo/adapter"
	"github.com/metacubex/mihomo/adapter/inbound"
	"github.com/metacubex/mihomo/adapter/provider"
	"github.com/metacubex/mihomo/component/age"
	"github.com/metacubex/mihomo/component/auth"
	"github.com/metacubex/mihomo/component/dialer"
	"github.com/metacubex/mihomo/component/resolver"
	"github.com/metacubex/mihomo/config"
	"github.com/metacubex/mihomo/constant"
	"github.com/metacubex/mihomo/hub"
	"github.com/metacubex/mihomo/hub/executor"
	"github.com/metacubex/mihomo/hub/route"
	authStore "github.com/metacubex/mihomo/listener/auth"
	LC "github.com/metacubex/mihomo/listener/config"
	"github.com/metacubex/mihomo/log"
	"github.com/metacubex/mihomo/tunnel"
)

var (
	configMu      sync.Mutex
	currentConfig *config.Config

	errConfigNotApplied = errors.New("config is not applied")
	errNotInitialized   = errors.New("not initialized")
)

var setupConfig = applyConfig

func handleSetupConfig(params *SetupParams) error {
	if !isInit.Load() {
		return errNotInitialized
	}
	return setupConfig(params)
}

func handleReadConfig(params PathParams) (*config.RawConfig, error) {
	return readRawConfig(params.Path)
}

func readRawConfig(path string) (*config.RawConfig, error) {
	defer scheduleLoadMemoryRelease()
	buf, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	return unmarshalRawConfig(buf)
}

func handleGetProxyDefinition(params NameParams) (map[string]any, error) {
	name := params.Name
	raw, err := readRawConfig(runningConfigPath())
	if err != nil {
		return nil, err
	}
	if proxy := lookupProxy(name); proxy != nil {
		if pdName := proxy.ProxyInfo().ProviderName; pdName != "" {
			pd, running := tunnel.ProvidersSnapshot()[pdName]
			mapping, declared := raw.ProxyProvider[pdName]
			if !running || !declared {
				return nil, nil
			}
			return provider.ProxyMapping(pd, mapping, name)
		}
	}
	for _, mapping := range raw.Proxy {
		if mapping["name"] == name {
			return mapping, nil
		}
	}
	return nil, nil
}

func handleValidateConfig(params PathParams) *string {
	if _, err := readRawConfig(params.Path); err != nil {
		message := err.Error()
		return &message
	}
	return nil
}

func handleDecryptConfig(params DecryptConfigParams) (string, error) {
	buf, err := os.ReadFile(params.Path)
	if err != nil {
		return "", err
	}
	buf, err = age.DecryptBytes(buf, string(params.AgeSecretKey))
	if err != nil {
		return "", err
	}
	return string(buf), nil
}

// mihomo writes the NTP time with settimeofday, which Android's app seccomp
// policy answers by killing the process rather than with EPERM.
var systemTimeWritable = runtime.GOOS != "android"

func loadConfig(path string) (*config.Config, error) {
	cfg, _, err := loadMountedConfig(path, nil)
	return cfg, err
}

func loadMountedConfig(path string, mounts *MountSetup) (*config.Config, *MountReport, error) {
	var report *MountReport
	if mounts != nil {
		document, mounted, err := mountedDocument(nil, path, mounts)
		if err != nil {
			return nil, nil, err
		}
		if err := writeConfigDocument(path, document); err != nil {
			return nil, nil, err
		}
		report = mounted
	}
	cfg, err := loadConfigFile(path)
	return cfg, report, err
}

func loadConfigFile(path string) (*config.Config, error) {
	buf, err := os.ReadFile(path)
	if err != nil {
		return nil, err
	}
	if buf, err = applyTailscaleOverridesToFile(path, buf); err != nil {
		return nil, err
	}
	cfg, err := executor.ParseWithBytes(buf)
	if err != nil {
		return nil, err
	}
	return withPlatformLimits(cfg), nil
}

func withPlatformLimits(cfg *config.Config) *config.Config {
	if cfg.NTP.WriteToSystem && !systemTimeWritable {
		log.Warnln("ntp write-to-system ignored: Android does not let apps set the system time")
		cfg.NTP.WriteToSystem = false
	}
	return cfg
}

func runningConfigPath() string {
	return filepath.Join(constant.Path.HomeDir(), "config.yaml")
}

func loadSetupConfig(params *SetupParams) (*config.Config, *MountReport, error) {
	path := runningConfigPath()
	if params.Base != nil {
		return loadConfigWithBase(params.Base, path, mountSetupOf(params))
	}
	return loadMountedConfig(path, mountSetupOf(params))
}

// A failed profile with mounts keeps the running config, or blocks; the
// mihomo default would send every connection direct.
func applyConfig(params *SetupParams) error {
	configMu.Lock()
	defer configMu.Unlock()
	if applyRulesPatch(params) {
		params.rulesOnly = true
		return nil
	}
	runningRules = nil
	runtime.GC()

	refreshGuardSuffixes()
	// Legacy direct setups without MITM turn it off even when refused.
	if !params.mitmManaged && params.Mitm == nil {
		handleMitmDisable()
	}
	// The candidate's own check covers a mounted profile: its failure is
	// kept below like any other refusal.
	candidate, err := prepareSetupConfig(params)
	var candidateBytes []byte
	defer func() {
		if candidate != nil {
			candidate.report.discardInputs()
		}
	}()
	if err == nil {
		defer os.Remove(candidate.path)
		candidateBytes, err = os.ReadFile(candidate.path)
		if err == nil {
			err = os.Rename(candidate.path, runningConfigPath())
		}
		if err == nil {
			scheduleReclaimOwnership()
		}
	}
	if err != nil {
		if params.Mounts == nil {
			var preflightErr *setupPreflightError
			if candidate != nil || errors.As(err, &preflightErr) {
				return configRejected(err, "unknown")
			}
			if currentConfig != nil {
				return configRejected(err, "kept")
			}
			return configRejected(err, "not_applied")
		}
		if currentConfig != nil && runningConfigKeepable() {
			logError("mounted profile rejected, the running config stays: %v", err)
			return mountRejected(err, mountOutcomeKept)
		}
	}
	clearTailscaleExit()
	applyOptions(params.Options)
	if params.mitmManaged {
		updateMitmIgnored(candidateBytes)
	} else {
		applyMitmSetup(params, candidateBytes)
	}
	setTailscaleSetup(params.Tailscale)
	replaced := tailscaleGenerationMark()
	markTailscaleReplaced(replaced)
	var cfg *config.Config
	var report *MountReport
	var targets map[string]struct{}
	if err == nil {
		tailscaleMu.Lock()
		tailscaleConfigs = candidate.configs
		tailscaleMu.Unlock()
		report = candidate.report
		cfg, err = executor.ParseWithBytes(candidateBytes)
		if err == nil {
			cfg = withPlatformLimits(cfg)
			targets = proxyTargets(cfg.Proxies)
		}
		if err != nil && params.Mounts == nil {
			return configRejected(err, "unknown")
		}
	}
	if err == nil {
		injectTailscaleManaged(cfg)
	}
	blocked := false
	if err != nil && params.Mounts != nil {
		logError("mounted profile rejected, every connection is rejected: %v", err)
		blocking, blockingErr := blockingConfig()
		if blockingErr != nil {
			return err
		}
		cfg, blocked = blocking, true
		clearTailscaleManaged()
	}

	currentConfig = cfg
	// The new instances must not start beside the old ones on one identity;
	// a blocked load closes what it built too.
	if err != nil {
		replaced = tailscaleGenerationMark()
	}
	closeTailscaleUpTo(replaced)
	installMountGate(report, cfg)
	previousProviders := runningProxyProviders()
	hub.ApplyConfig(cfg)
	if runtimeErr := takeMountRuntimeError(); runtimeErr != nil {
		logError("mounted profile reaches Tailscale through a mounted node, every connection is rejected: %v", runtimeErr)
		if blocking, blockingErr := blockingConfig(); blockingErr == nil {
			clearTailscaleManaged()
			installMountGate(nil, blocking)
			currentConfig, err, blocked = blocking, runtimeErr, true
			maps.Copy(previousProviders, runningProxyProviders())
			hub.ApplyConfig(blocking)
		}
	}
	closeReplacedProviders(previousProviders)
	// Published once the config runs and its runtime check is settled, so a
	// readback never names a revision that is not live or is about to block.
	setMountState(report, blocked, err != nil && !blocked)
	if err == nil {
		logSkippedMountSources(report)
	}
	publishTailscaleManaged()
	startTailscaleManaged()
	currentRuleTable.observe()
	patchSelectGroup(followMountSelections(params.SelectedMap, report))
	followTailscaleExitSelections(params.SelectedMap)
	if blocked {
		// The blocked profile's own listeners, a proxy: DIRECT one too, stay
		// closed; the ports and TUN stay so nothing falls back to the system.
		listeners := *cfg
		listeners.Listeners = nil
		updateListeners(&listeners)
	} else {
		updateListeners(cfg)
	}
	// After the listeners: a probe sent while the TUN is rebuilt carries the
	// older epoch, and its failure goes with it.
	bumpRouteEpoch()
	reconcileGeoUpdater()
	scheduleLoadMemoryRelease()
	if blocked {
		return mountRejected(err, mountOutcomeBlocked)
	}
	if err != nil {
		return configRejected(err, "unknown")
	}
	recordRulesBaseline(params, candidate, candidateBytes, cfg, targets)
	return nil
}

func configRejected(err error, outcome string) error {
	return &MethodError{Code: "config_rejected", Message: err.Error(), Details: map[string]string{"outcome": outcome}}
}

func updateConfig(params *UpdateParams) error {
	configMu.Lock()
	defer configMu.Unlock()
	if currentConfig == nil {
		return errConfigNotApplied
	}

	general := currentConfig.General
	if params.MixedPort != nil {
		general.MixedPort = *params.MixedPort
	}
	if params.AllowLan != nil {
		general.AllowLan = *params.AllowLan
	}
	if params.FindProcessMode != nil {
		general.FindProcessMode = *params.FindProcessMode
		tunnel.SetFindProcessMode(general.FindProcessMode)
	}
	if params.TCPConcurrent != nil {
		general.TCPConcurrent = *params.TCPConcurrent
		dialer.SetTcpConcurrent(general.TCPConcurrent)
	}
	if params.UnifiedDelay != nil {
		general.UnifiedDelay = *params.UnifiedDelay
		adapter.UnifiedDelay.Store(general.UnifiedDelay)
	}
	routeChange := routeUnchanged
	if params.Mode != nil {
		if general.Mode != *params.Mode {
			routeChange = routeMoved
		}
		general.Mode = *params.Mode
		tunnel.SetMode(general.Mode)
	}
	if params.LogLevel != nil {
		general.LogLevel = *params.LogLevel
		log.SetLevel(general.LogLevel)
	}
	// Turning IPv6 on moves a direct dial to another exit address while the
	// route it takes stays the same.
	if params.IPv6 != nil {
		if general.IPv6 != *params.IPv6 {
			routeChange = routeReset
		}
		general.IPv6 = *params.IPv6
		resolver.DisableIPv6 = !general.IPv6
	}
	if params.Tun != nil {
		patchTun(&general.Tun, params.Tun)
	}
	patchController(params)
	if params.Authentication != nil {
		applyAuthentication(currentConfig, *params.Authentication)
	}
	if params.Options != nil {
		applyOptions(*params.Options)
	}

	updateListeners(currentConfig)
	for geoType, link := range params.GeoXUrl {
		setGeoResourceUrl(geoType, link)
	}
	syncGeoUpdater(params.GeoAutoUpdate, params.GeoUpdateInterval)
	if routeChange != routeUnchanged {
		changeRoute(routeChange)
	}
	return nil
}

func applyOptions(options CoreOptions) {
	setTestURL(options.TestURL)
	provider.SetDefaultTestTimeout(timeoutFromMillis(options.DelayTestTimeout, 0))
	skipCertVerify.Store(options.SkipCertVerify)
	mitmCapture.Store(options.MITMCapture)
	mitmCaptures.setEnabled(options.MITMCapture)
}

func patchTun(target *LC.Tun, params *tunSchema) {
	if params.Enable != nil {
		target.Enable = *params.Enable
	}
	if params.AutoRoute != nil {
		target.AutoRoute = *params.AutoRoute
	}
	if params.Device != nil {
		target.Device = *params.Device
	}
	if params.Stack != nil {
		target.Stack = *params.Stack
	}
}

func routeConfig(cfg *config.Config) *route.Config {
	controller := cfg.Controller
	routeCfg := &route.Config{
		Addr:        controller.ExternalController,
		TLSAddr:     controller.ExternalControllerTLS,
		UnixAddr:    controller.ExternalControllerUnix,
		PipeAddr:    controller.ExternalControllerPipe,
		RoutingMark: controller.ExternalControllerRoutingMark,
		Secret:      controller.Secret,
		DohServer:   controller.ExternalDohServer,
		IsDebug:     cfg.General.LogLevel == log.DEBUG,
		Cors: route.Cors{
			AllowOrigins:        controller.Cors.AllowOrigins,
			AllowPrivateNetwork: controller.Cors.AllowPrivateNetwork,
		},
	}
	if cfg.TLS != nil {
		routeCfg.Certificate = cfg.TLS.Certificate
		routeCfg.PrivateKey = cfg.TLS.PrivateKey
		routeCfg.ClientAuthType = cfg.TLS.ClientAuthType
		routeCfg.ClientAuthCert = cfg.TLS.ClientAuthCert
		routeCfg.EchKey = cfg.TLS.EchKey
	}
	return routeCfg
}

func patchController(params *UpdateParams) {
	controller := currentConfig.Controller
	address, secret := controller.ExternalController, controller.Secret
	if params.ExternalController != nil {
		address = *params.ExternalController
	}
	if params.Secret != nil {
		secret = *params.Secret
	}
	if address == controller.ExternalController && secret == controller.Secret {
		return
	}
	controller.ExternalController, controller.Secret = address, secret
	route.ReCreateServer(routeConfig(currentConfig))
}

func applyAuthentication(cfg *config.Config, authentication []string) {
	users := make([]auth.AuthUser, 0, len(authentication))
	for _, line := range authentication {
		if user, pass, found := strings.Cut(line, ":"); found {
			users = append(users, auth.AuthUser{User: user, Pass: pass})
		}
	}
	cfg.General.Authentication = authentication
	cfg.Users = users
	authStore.Default.SetAuthenticator(auth.NewAuthenticator(users))
	if len(users) > 0 {
		// A loopback exemption would let any local app bypass the credentials.
		cfg.General.SkipAuthPrefixes = nil
		inbound.SetSkipAuthPrefixes(nil)
	}
}
