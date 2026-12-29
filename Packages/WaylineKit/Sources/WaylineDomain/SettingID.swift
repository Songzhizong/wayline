/// Stable field identifiers shared by validation, diagnostics and navigation.
public enum SettingID: CaseIterable, Sendable {
    case appearanceDefaults, proxyDefaults, listDefaults, systemDefaults, tunDefaults, kernelDefaults, testingDefaults
    case login, silent, language, dock, confirmQuit
    case startup
    case scheme, transparency, bits, scale
    case cat, rates, rateStyle, refresh, hideRates, mode, node
    case ports, mixed, http, socks, keepLocal
    case terminal, webAddress, socksAddress
    case lan, lanAddress, auth
    case capture
    case bypassLAN, simple, bypass
    case system, systemHTTP, systemHTTPS, systemSocks, services, manual, reapply, conflict
    case autoRoute, detect
    case dns, ipv6
    case stack, mtu, device, strict, included, excluded
    case connection, tcp, delay, interface, fingerprint, keepAlive, idle, interval
    case process, sniffer, protocols, override, force, skip
    case url, timeout, concurrency, scope, measure, automatic, testInterval, launch
    case network, fast, slow
    case geoUpdate, geoInterval, geoIP, geoSite, mmdb, asn
    case engine, check, preview
    case service
    case networkHistory, websiteHistory
    case appLevel, kernelLevel, disk, cleanup, retention, limit, records, diagnostics
    case storage, delays, traffic, logs, reset
    case previous, backup, restore
    case version, update, environment, changes, licenses
}
