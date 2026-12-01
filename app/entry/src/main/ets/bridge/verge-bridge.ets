/**
 * verge-bridge.ets — ArkTS side of the Tauri v2 IPC shim.
 *
 * Receives every non-event invoke() from the Verge React UI via the
 * javaScriptProxy `ohosBridge.dispatch(id, cmd, argsJson)` and resolves it
 * with `window.__ohosResolve(id, ok, payloadJson)` through runJavaScript.
 * Events flow back via `window.__ohosEmit(name, payloadJson)`.
 *
 * Command coverage (P2):
 *   - real: core lifecycle, runtime state, profile store, proxy view/delay,
 *           verge config store, VPN start/stop
 *   - tolerant stubs: desktop-only commands return defaults the UI survives
 *   - unknown commands resolve `null` (UI shows a notice, does not crash)
 */
import bridge from 'libentry.so'
import { webview } from '@kit.ArkWeb'
import { fileIo as fs } from '@kit.CoreFileKit'
import { util } from '@kit.ArkTS'
import { hilog } from '@kit.PerformanceAnalysisKit'
import common from '@ohos.app.ability.common'
import Want from '@ohos.app.ability.Want'
import vpnExtension from '@ohos.net.vpnExtension'
import { http } from '@kit.NetworkKit'
import { BusinessError } from '@kit.BasicServicesKit'
import { fetchSubscriptionTo, SubscriptionFetchResult } from '../subscription/subscription-fetcher'

const TAG = 'VergeBridge'
const DOMAIN = 0x0666
const BUNDLE_NAME = 'io.github.clashverge.ai'
const VPN_ABILITY = 'VergeVpnAbility'
const VPN_STATUS_FILE = 'verge-vpn-status.txt'
const DEFAULT_MIXED_PORT = 7890
/**
 * Default clash mode. Verge persists the user's choice in verge.json
 * (`clash_mode`); the profile's own `mode:` must not win, because that file is
 * a remote subscription the user does not edit.
 */
const DEFAULT_CLASH_MODE = 'rule'

/** Payload returned to the UI on a successful subscription download. */
interface SubscriptionOkView {
  bytes: number
  source: string
}

// ---------- payload shapes (mirror src/types/proxy-view.ts + cmds.ts) ----------

interface RunStateView {
  mode: string
  service: string
  serviceUnavailableReason: Object | null
  pendingAction: Object | null
  sidecarAllowed: boolean
  isAdmin: boolean
  opInFlight: boolean
  serviceUsable: boolean
  tunCapable: boolean
  serviceNeedsAttention: boolean
}

interface ProxyViewV1View {
  schemaVersion: number
  orderSource: string
  providerState: string
  global: Object | null
  direct: Object | null
  groups: Array<ProxyGroupViewView>
  records: Record<string, Object>
  standalone: Array<string>
  providers: Array<Object>
}

interface ProxyGroupViewView {
  name: string
  type: string
  alive: boolean
  now: string
  history: Array<Object>
  members: Array<MemberRefView>
  udp: boolean
  xudp: boolean
  tfo: boolean
  mptcp: boolean
  smux: boolean
}

interface MemberRefView {
  kind: string
  name: string
  recordId: string
}

interface ProxyNodeViewView {
  recordId: string
  name: string
  type: string
  alive: boolean
  history: Array<Object>
  source: Object
  udp: boolean
  xudp: boolean
  tfo: boolean
  mptcp: boolean
  smux: boolean
}

interface NodeSourceView {
  kind: string
  proxyName: string
}

interface ProfilesView {
  current: string | null
  items: Array<Object>
}

interface ProfileItemView {
  uid: string
  type: string
  name: string
  url: string
  updated: number
}

interface ListenerOutcomeView {
  ok: boolean
  listener: Object | null
}

interface ListenerDetailView {
  listening: boolean
  address: string
  port: number
}

interface SystemInfoView {
  system_name: string
  system_version: string
  system_kernel_version: string
  system_arch: string
  app_version: string
  app_core_mode: string
  app_is_admin: boolean
}

interface ValidationView {
  status: string
  errors: Array<Object>
}

/** plugin:mihomo|get_version payload. */
interface CoreVersionView {
  version: string
  meta: boolean
}

/** plugin:mihomo|get_connections empty payload. */
interface CoreConnectionsView {
  downloadTotal: number
  uploadTotal: number
  connections: Array<Object>
}

/** Staged Tauri-http-plugin response (fetch_send metadata + full body). */
interface HttpStagedResponse {
  status: number
  statusText: string
  url: string
  headers: Array<Array<string>>
  body: Array<number>
}

/** plugin:http|fetch_send payload (the UI destructures status/headers/rid). */
interface HttpSendView {
  status: number
  statusText: string
  url: string
  headers: Array<Array<string>>
  rid: string
}

export class VergeBridge {
  private controller: webview.WebviewController
  private filesDir: string
  private bundleCodeDir: string
  private coreDir: string
  private runtimeConfigPath: string
  private profilesDir: string
  private profilesStorePath: string
  private vergeConfigPath: string
  private vpnStatusPath: string
  coreDesired: boolean = false
  private coreEnsureRequested: boolean = false
  private uptimeStart: number = Date.now()
  /** True while the tun is being handed over to the VPN extension. */
  private vpnHandover: boolean = false

  constructor(controller: webview.WebviewController, context: common.UIAbilityContext) {
    this.controller = controller
    this.filesDir = context.filesDir
    this.bundleCodeDir = context.bundleCodeDir
    this.coreDir = `${this.filesDir}/clash`
    this.runtimeConfigPath = `${this.coreDir}/runtime.yaml`
    this.profilesDir = `${this.filesDir}/profiles`
    this.profilesStorePath = `${this.filesDir}/profiles.json`
    this.vergeConfigPath = `${this.filesDir}/verge.json`
    this.vpnStatusPath = `${this.filesDir}/${VPN_STATUS_FILE}`
    for (const dir of [this.coreDir, this.profilesDir]) {
      try {
        if (!fs.accessSync(dir)) fs.mkdirSync(dir, true)
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'mkdir %{public}s failed: %{public}s', dir, JSON.stringify(e))
      }
    }
  }

  // ---------- transport ----------

  /**
   * Download a subscription, native netstack first, Rust/ureq fallback.
   *
   * Both `import_profile` and `update_profile` funnel through here so the
   * network call never blocks the ArkTS main thread (the old synchronous
   * `bridge.subscriptionFetch` did) and so every failure carries its real
   * cause back to the UI instead of an opaque `rc=-1`.
   */
  private fetchSubscription(
    id: string,
    url: string,
    outPath: string,
    onSuccess: () => void
  ): void {
    fetchSubscriptionTo(url, outPath)
      .then((res: SubscriptionFetchResult) => this.onSubscriptionFetched(id, url, outPath, res, onSuccess))
      .catch((e: BusinessError) => {
        // Should not happen (fetchSubscriptionTo never throws) but keep the
        // promise contract honest: still fall back before giving up.
        hilog.warn(DOMAIN, TAG, 'native fetch rejected for %{public}s: %{public}s', url, JSON.stringify(e))
        this.rustFallbackFetch(id, url, outPath, `native path threw: ${JSON.stringify(e)}`, onSuccess)
      })
  }

  private onSubscriptionFetched(
    id: string,
    url: string,
    outPath: string,
    res: SubscriptionFetchResult,
    onSuccess: () => void
  ): void {
    if (res.error.length === 0) {
      onSuccess()
      const ok: SubscriptionOkView = { bytes: res.bytes, source: res.source }
      this.resolve(id, true, ok)
      return
    }
    // Native netstack failed (DNS / TLS / HTTP / body). Retry over the Rust
    // ureq/rustls path before surfacing both errors, so a device with a working
    // musl stack still succeeds.
    this.rustFallbackFetch(id, url, outPath, res.error, onSuccess)
  }

  private rustFallbackFetch(
    id: string,
    url: string,
    outPath: string,
    nativeError: string,
    onSuccess: () => void
  ): void {
    let rc = -1
    let err = 'bridge unavailable'
    try {
      rc = bridge.subscriptionFetch(url, outPath)
      if (rc <= 0) err = bridge.lastError()
    } catch (e) {
      err = JSON.stringify(e)
    }
    if (rc > 0) {
      hilog.warn(DOMAIN, TAG, 'native fetch failed (%{public}s) but rustls fallback got %{public}d bytes', nativeError, rc)
      onSuccess()
      const ok: SubscriptionOkView = { bytes: rc, source: 'rustls' }
      this.resolve(id, true, ok)
      return
    }
    this.resolve(id, false, `subscription fetch failed: ${nativeError} | rustls fallback: ${err}`)
  }
  dispatch(id: string, cmd: string, argsJson: string): void {
    hilog.debug(DOMAIN, TAG, 'cmd=%{public}s', cmd)
    let args: Record<string, Object> = {}
    if (argsJson.length > 0) {
      try {
        args = JSON.parse(argsJson) as Record<string, Object>
      } catch (e) {
        args = {}
      }
    }
    try {
      this.handle(id, cmd, args)
    } catch (e) {
      this.resolve(id, false, `verge-bridge: ${JSON.stringify(e)}`)
    }
  }

  private resolve(id: string, ok: boolean, payload: Object | null): void {
    const script = `window.__ohosResolve(${JSON.stringify(id)}, ${ok}, ${JSON.stringify(payload)})`
    this.runJs(script)
  }

  private emit(event: string, payload: Object | null): void {
    const script = `window.__ohosEmit(${JSON.stringify(event)}, ${JSON.stringify(payload)})`
    this.runJs(script)
  }

  private runJs(script: string): void {
    this.controller.runJavaScript(script, (err: BusinessError) => {
      if (err) hilog.warn(DOMAIN, TAG, 'runJs failed: %{public}s', err.message)
    })
  }

  // ---------- helpers ----------

  private str(args: Record<string, Object>, key: string, fallback: string): string {
    const v = args[key]
    return typeof v === 'string' ? v : fallback
  }

  private num(args: Record<string, Object>, key: string, fallback: number): number {
    const v = args[key]
    return typeof v === 'number' ? v : fallback
  }

  private readJsonFile(path: string): Record<string, Object> {
    try {
      if (!fs.accessSync(path)) return {}
      const text = fs.readTextSync(path)
      if (text.length === 0) return {}
      return JSON.parse(text) as Record<string, Object>
    } catch (e) {
      return {}
    }
  }

  private writeJsonFile(path: string, obj: Object): void {
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC)
    try {
      fs.writeSync(file.fd, JSON.stringify(obj))
    } finally {
      fs.closeSync(file)
    }
  }

  private readTextFile(path: string): string {
    try {
      if (!fs.accessSync(path)) return ''
      return fs.readTextSync(path)
    } catch (e) {
      return ''
    }
  }

  private writeTextFile(path: string, text: string): void {
    const file = fs.openSync(path, fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC)
    try {
      fs.writeSync(file.fd, text)
    } finally {
      fs.closeSync(file)
    }
  }

  private readProfilesStore(): Record<string, Object> {
    return this.readJsonFile(this.profilesStorePath)
  }

  private saveProfilesStore(store: Record<string, Object>): void {
    this.writeJsonFile(this.profilesStorePath, store)
  }

  private items(store: Record<string, Object>): Array<Object> {
    const v = store['items']
    return Array.isArray(v) ? (v as Array<Object>) : new Array<Object>()
  }

  private findItem(store: Record<string, Object>, uid: string): Record<string, Object> | null {
    for (const it of this.items(store)) {
      const o = it as Record<string, Object>
      if (o['uid'] === uid) return o
    }
    return null
  }

  private profilePath(uid: string): string {
    return `${this.profilesDir}/${uid}.yaml`
  }

  private currentProfileUid(store: Record<string, Object>): string {
    const current = store['current']
    return typeof current === 'string' ? current : ''
  }

  coreRunning(): boolean {
    try {
      // The core is a c-shared library loaded into this process (HarmonyOS
      // forbids execve of app-owned files), so ask the loaded library.
      return bridge.coreIsRunningEmbedded() > 0
    } catch (e) {
      return false
    }
  }

  /**
   * True when the VPN extension owns a traffic-serving core.
   *
   * The status file alone is not enough: it is written by the extension and
   * can go stale if the extension is killed, and the UI process cannot see
   * that process. The reachable controller is authoritative — the core is
   * serving the tunnel only when `tun.enable` is true in `/configs` (the UI
   * process's own core always runs with TUN off).
   */
  private vpnActive(): boolean {
    const status = this.readTextFile(this.vpnStatusPath)
    if (status !== 'started') return false
    return this.tunEnabledInCore()
  }

  /** True when the core reachable on 127.0.0.1:9090 has its TUN up. */
  private tunEnabledInCore(): boolean {
    try {
      const raw = bridge.coreRestGet('/configs')
      if (raw.length === 0) return false
      const cfg = JSON.parse(raw) as Record<string, Object>
      const tun = cfg['tun'] as Record<string, Object>
      if (tun === undefined || tun === null) return false
      return tun['enable'] === true
    } catch (e) {
      return false
    }
  }

  /** Any core the UI can drive: this process's embedded one or the VPN's. */
  private coreAvailable(): boolean {
    return this.coreRunning() || this.vpnActive()
  }

  private generateConfig(): void {
    const store = this.readProfilesStore()
    const uid = this.currentProfileUid(store)
    if (uid.length === 0) return
    const profile = this.profilePath(uid)
    if (!fs.accessSync(profile)) return
    bridge.configGenerate(profile, this.runtimeConfigPath)
    // configGenerate rebuilds runtime.yaml from the remote profile, which
    // carries its own `mode:` (almost always `rule`). Without re-applying the
    // user's choice here, every restart — including the one inside
    // patch_clash_mode — silently reverted global/direct back to rule.
    this.applyPersistedMode()
  }

  /** Read the mode the user picked, falling back to the default. */
  private persistedMode(): string {
    const cfg = this.readJsonFile(this.vergeConfigPath)
    const m = cfg['clash_mode']
    if (typeof m === 'string' && (m === 'rule' || m === 'global' || m === 'direct')) return m
    return DEFAULT_CLASH_MODE
  }

  /** Rewrite `mode:` in the generated runtime config. */
  private applyPersistedMode(): void {
    const mode = this.persistedMode()
    const yaml = this.readTextFile(this.runtimeConfigPath)
    if (yaml.length === 0) return
    const patched = /^mode:.*$/m.test(yaml)
      ? yaml.replace(/^mode:.*$/m, `mode: ${mode}`)
      : `${yaml.trimEnd()}\nmode: ${mode}\n`
    this.writeTextFile(this.runtimeConfigPath, patched)
  }

  /**
   * In global mode every connection goes through the GLOBAL selector. mihomo
   * initialises that selector to DIRECT, so switching to global without this
   * silently sent all traffic out unproxied while the UI still claimed "global".
   * Point GLOBAL at a real node (preferring a proxy group, whose own selection
   * already picked a healthy node) whenever it currently sits on DIRECT/REJECT.
   */
  private ensureGlobalNode(): void {
    if (this.persistedMode() !== 'global') return
    if (!this.coreAvailable()) return
    try {
      const raw = bridge.coreRestGet('/proxies/GLOBAL')
      if (raw.length === 0) return
      const g = JSON.parse(raw) as Record<string, Object>
      const now = typeof g['now'] === 'string' ? g['now'] as string : ''
      if (now.length > 0 && now !== 'DIRECT' && now !== 'REJECT') return
      const members: Array<string> = Array.isArray(g['all']) ? (g['all'] as Array<string>) : []
      // Prefer a group (e.g. ♻️ 自动选择) — it already resolves to a live node.
      const groupsRaw = bridge.coreRestGet('/proxies')
      const groupNames: Record<string, boolean> = {}
      if (groupsRaw.length > 0) {
        const all = JSON.parse(groupsRaw) as Record<string, Object>
        const proxMap = all['proxies']
        if (proxMap !== undefined && proxMap !== null) {
          const m = proxMap as Record<string, Object>
          for (const k of Object.keys(m)) {
            const o = m[k] as Record<string, Object>
            if (Array.isArray(o['all'])) groupNames[k] = true
          }
        }
      }
      let pick = ''
      for (const name of members) {
        if (name === 'DIRECT' || name === 'REJECT') continue
        if (groupNames[name] === true) { pick = name; break }
      }
      if (pick.length === 0) {
        for (const name of members) {
          if (name !== 'DIRECT' && name !== 'REJECT') { pick = name; break }
        }
      }
      if (pick.length === 0) return
      bridge.coreRestApply('PUT', `/proxies/GLOBAL`, `{"name":${JSON.stringify(pick)}}`)
      hilog.info(DOMAIN, TAG, 'global mode: GLOBAL %{public}s -> %{public}s', now, pick)
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'ensureGlobalNode failed: %{public}s', JSON.stringify(e))
    }
  }

  /** Start the core when a profile is active; safe to call repeatedly. */
  ensureCore(): void {
    if (this.coreEnsureRequested) return
    if (this.vpnHandover) return
    try {
      const running = this.coreRunning()
      const vpn = this.vpnActive()
      const uid = this.currentProfileUid(this.readProfilesStore())
      hilog.info(DOMAIN, TAG, 'ensureCore running=%{public}s vpn=%{public}s uid=%{public}s',
        String(running), String(vpn), uid)
      if (!running && !vpn && uid.length > 0) {
        // Resume the tunnel after an app/device restart: the extension is a
        // separate process, so "core not running" is true even while the tun
        // is up; REST already said it is not. Verify the extension really is
        // gone before falling back to the in-process core.
        const cfg = this.readJsonFile(this.vergeConfigPath)
        if (cfg['enable_tun_mode'] === true) {
          hilog.info(DOMAIN, TAG, 'ensureCore: resuming TUN from verge config')
          this.startVpn()
        } else {
          this.startCore()
        }
      }
      this.coreEnsureRequested = true
    } catch (e) {
      // Leave the flag unset so the next get_profiles retries.
      hilog.warn(DOMAIN, TAG, 'ensureCore failed: %{public}s', JSON.stringify(e))
    }
  }

  private startCore(): void {
    // During the VPN handover the extension owns the ports; spawning the
    // in-process core now would make the extension's mihomo fail to bind.
    if (this.vpnHandover) {
      this.coreDesired = false
      return
    }
    // A restart or a repeated toggle must not spawn a second instance.
    if (this.coreRunning()) {
      this.coreDesired = true
      return
    }
    this.generateConfig()
    // If the VPN extension owns the core, do not spawn a second instance in
    // this process (the extension's supervisor restarts it); just regenerate
    // the runtime config so the next VPN start picks up the new profile.
    if (this.vpnActive()) {
      this.coreDesired = false
      return
    }
    const rc = bridge.coreStartEmbedded(this.runtimeConfigPath, this.coreDir)
    hilog.info(DOMAIN, TAG, 'coreStartEmbedded cfg=%{public}s rc=%{public}d running=%{public}d',
      this.runtimeConfigPath, rc, bridge.coreIsRunningEmbedded())
    this.coreDesired = rc === 0
    if (rc === 0) this.ensureGlobalNode()
    this.emit('verge://run-state-changed', this.runStatePayload())
  }

  private stopCore(): void {
    bridge.coreStopEmbedded()
    this.coreDesired = false
    this.emit('verge://run-state-changed', this.runStatePayload())
  }

  restartCore(): void {
    this.proxiesCache = {}
    // Under TUN the VPN extension owns the core; restarting only this
    // process's core would leave the tunnel serving a stale profile.
    if (this.vpnActive()) {
      this.restartVpn()
      return
    }
    this.stopCore()
    this.startCore()
  }

  private runStatePayload(): RunStateView {
    const running = this.coreAvailable()
    const state: RunStateView = {
      mode: running ? 'Sidecar' : 'NotRunning',
      service: 'none',
      serviceUnavailableReason: null,
      pendingAction: null,
      sidecarAllowed: true,
      isAdmin: true,
      opInFlight: false,
      serviceUsable: false,
      tunCapable: true,
      serviceNeedsAttention: false,
    }
    return state
  }

  private proxyViewPayload(): ProxyViewV1View {
    const empty: ProxyViewV1View = {
      schemaVersion: 1,
      orderSource: 'runtime',
      providerState: 'ready',
      global: null,
      direct: null,
      groups: new Array<ProxyGroupViewView>(),
      records: {},
      standalone: new Array<string>(),
      providers: new Array<Object>(),
    }
    if (!this.coreAvailable()) return empty
    const raw = bridge.coreRestGet('/proxies')
    if (raw.length === 0) {
      hilog.warn(DOMAIN, TAG, 'proxyView REST empty: %{public}s', bridge.lastError())
    }
    if (raw.length === 0) return empty
    try {
      const data = JSON.parse(raw) as Record<string, Object>
      // mihomo GET /proxies returns {"proxies": {"<name>": {...}}}. Selector,
      // url-test, fallback and load-balance entries carry "all"; those are the
      // groups. Group members may themselves be groups, so every member must
      // resolve either as a node record or as a group reference — the UI throws
      // "Proxy view record not found" otherwise.
      const proxMap = data['proxies']
      const entries: Array<Object> = new Array<Object>()
      if (proxMap !== undefined && proxMap !== null && typeof proxMap === 'object') {
        const m = proxMap as Record<string, Object>
        for (const key of Object.keys(m)) entries.push(m[key] as Object)
      }
      const groupNames: Record<string, boolean> = {}
      for (const e of entries) {
        const o = e as Record<string, Object>
        if (Array.isArray(o['all'])) groupNames[o['name'] as string] = true
      }
      const records: Record<string, Object> = {}
      for (const e of entries) {
        const o = e as Record<string, Object>
        const name = o['name'] as string
        const history: Array<Object> = Array.isArray(o['history']) ? (o['history'] as Array<Object>) : new Array<Object>()
        const src: NodeSourceView = { kind: 'core', proxyName: name }
        const node: ProxyNodeViewView = {
          recordId: name,
          name,
          type: o['type'] !== undefined ? (o['type'] as string) : 'Shadowsocks',
          alive: o['alive'] !== false,
          history,
          source: src,
          udp: o['udp'] === true,
          xudp: false,
          tfo: o['tfo'] === true,
          mptcp: false,
          smux: false,
        }
        records[name] = node
      }
      const groups: Array<ProxyGroupViewView> = new Array<ProxyGroupViewView>()
      let globalGroup: ProxyGroupViewView | null = null
      for (const e of entries) {
        const o = e as Record<string, Object>
        const name = o['name'] as string
        if (!Array.isArray(o['all'])) continue
        const all: Array<Object> = o['all'] as Array<Object>
        const members: Array<MemberRefView> = new Array<MemberRefView>()
        for (const n of all) {
          const memberName = n as string
          const isGroup = groupNames[memberName] === true
          const ref: MemberRefView = {
            kind: isGroup ? 'group' : 'node',
            name: memberName,
            recordId: isGroup ? '' : memberName,
          }
          members.push(ref)
        }
        const group: ProxyGroupViewView = {
          name,
          type: o['type'] !== undefined ? (o['type'] as string) : 'Selector',
          alive: true,
          now: o['now'] !== undefined ? (o['now'] as string) : '',
          history: new Array<Object>(),
          members,
          udp: false,
          xudp: false,
          tfo: false,
          mptcp: false,
          smux: false,
        }
        // GLOBAL is exposed through its own `global` field. Keep it out of
        // `groups`: the UI picks its "current node" group from this list and
        // falls back to groups[0] when no name matches, so a leading GLOBAL
        // (whose `now` is DIRECT under rule mode) made Home claim there was
        // "no active proxy node" even though the real selectors were fine.
        if (name === 'GLOBAL') {
          globalGroup = group
          continue
        }
        groups.push(group)
      }
      const standalone: Array<string> = new Array<string>()
      for (const e of entries) {
        const o = e as Record<string, Object>
        const name = o['name'] as string
        if (groupNames[name] !== true && name !== 'DIRECT' && name !== 'REJECT') {
          standalone.push(name)
        }
      }
      const view: ProxyViewV1View = {
        schemaVersion: 1,
        orderSource: 'runtime',
        providerState: 'ready',
        global: globalGroup,
        direct: records['DIRECT'] !== undefined ? records['DIRECT'] : null,
        groups,
        records,
        standalone,
        providers: new Array<Object>(),
      }
      return view
    } catch (e) {
      return empty
    }
  }

  private baseConfigPayload(): Object {
    const raw = this.restConfigs()
    const map: Record<string, string> = {
      'socks-port': 'socksPort',
      'redir-port': 'redirPort',
      'tproxy-port': 'tproxyPort',
      'mixed-port': 'mixedPort',
      'allow-lan': 'allowLan',
      'bind-address': 'bindAddress',
      'log-level': 'logLevel',
      'unified-delay': 'unifiedDelay',
      'interface-name': 'interfaceName',
      'find-process-mode': 'findProcessMode',
      'tcp-concurrent': 'tcpConcurrent',
      'external-controller': 'externalController',
      'external-controller-cors': 'externalControllerCors',
    }
    const out: Record<string, Object> = {}
    for (const k of Object.keys(raw)) {
      const nk = map[k] !== undefined ? map[k] : k
      out[nk] = raw[k]
    }
    return out
  }

  /** mihomo GET /configs, or defaults when the core is not running. */
  private restConfigs(): Record<string, Object> {
    if (this.coreAvailable()) {
      try {
        const raw = JSON.parse(bridge.coreRestGet('/configs')) as Record<string, Object>
        if (Object.keys(raw).length > 0) return raw
      } catch (e) {
        // fall through to defaults
      }
    }
    const d: Record<string, Object> = {}
    d['port'] = 0
    d['socks-port'] = 0
    d['redir-port'] = 0
    d['tproxy-port'] = 0
    d['mixed-port'] = DEFAULT_MIXED_PORT
    d['allow-lan'] = false
    d['mode'] = this.persistedMode()
    d['log-level'] = 'info'
    d['ipv6'] = false
    return d
  }

  // ---------- command dispatch ----------

  private handle(id: string, cmd: string, args: Record<string, Object>): void {
    switch (cmd) {
      case 'get_runtime_state':
        this.resolve(id, true, this.runStatePayload())
        return
      case 'plugin:app|version':
        this.resolve(id, true, '0.3.0')
        return
      case 'plugin:app|name':
        this.resolve(id, true, 'Clash Verge')
        return
      // ---- Tauri window plugin -------------------------------------------
      // The UI polls these on the Home dashboard. When they were unimplemented
      // they fell through to `default` and returned null, so
      // `isVisible()` looked falsy and the traffic sampler never started —
      // the graph stayed at "数据点: 0" forever.
      case 'plugin:window|is_visible':
        this.resolve(id, true, true)
        return
      case 'plugin:window|is_focused':
        this.resolve(id, true, true)
        return
      case 'plugin:window|is_maximized':
      case 'plugin:window|is_fullscreen':
      case 'plugin:window|is_minimized':
      case 'plugin:window|is_decorated':
      case 'plugin:window|is_resizable':
      case 'plugin:window|is_maximizable':
      case 'plugin:window|is_minimizable':
      case 'plugin:window|is_closable':
      case 'plugin:window|is_always_on_top':
      case 'plugin:window|is_enabled':
        this.resolve(id, true, true)
        return
      case 'plugin:window|inner_size': {
        const size: Record<string, Object> = {}
        size['width'] = 429
        size['height'] = 931
        size['type'] = 'Physical'
        this.resolve(id, true, size)
        return
      }
      case 'plugin:window|inner_position': {
        const pos: Record<string, Object> = {}
        pos['x'] = 0
        pos['y'] = 0
        pos['type'] = 'Physical'
        this.resolve(id, true, pos)
        return
      }
      case 'plugin:window|scale_factor':
        this.resolve(id, true, 3.0)
        return
      case 'plugin:window|theme':
        this.resolve(id, true, 'light')
        return
      case 'plugin:window|title':
        this.resolve(id, true, 'Clash Verge')
        return
      case 'plugin:window|activity_name':
        this.resolve(id, true, 'EntryAbility')
        return
      // Window mutators are meaningless on a single full-screen phone window.
      // Acknowledge them so callers do not treat the UI as broken.
      case 'plugin:window|set_title':
      case 'plugin:window|set_size':
      case 'plugin:window|set_position':
      case 'plugin:window|set_resizable':
      case 'plugin:window|set_maximizable':
      case 'plugin:window|set_minimizable':
      case 'plugin:window|set_closable':
      case 'plugin:window|set_always_on_top':
      case 'plugin:window|set_decorations':
      case 'plugin:window|set_shadow':
      case 'plugin:window|set_theme':
      case 'plugin:window|set_title_bar_style':
      case 'plugin:window|set_skip_taskbar':
      case 'plugin:window|set_visible_on_all_workspaces':
      case 'plugin:window|set_progress_bar':
      case 'plugin:window|set_size_constraints':
      case 'plugin:window|set_simple_fullscreen':
      case 'plugin:window|start_dragging':
      case 'plugin:window|start_resize_dragging':
      case 'plugin:window|maximize':
      case 'plugin:window|unmaximize':
      case 'plugin:window|minimize':
      case 'plugin:window|unminimize':
      case 'plugin:window|toggle_maximize':
      case 'plugin:window|show':
      case 'plugin:window|hide':
      case 'plugin:window|center':
      case 'plugin:window|set_focus':
        this.resolve(id, true, null)
        return
      case 'plugin:http|fetch':
        this.httpFetch(id, args)
        return
      case 'plugin:http|fetch_send':
        this.httpSend(id, args)
        return
      case 'plugin:http|fetch_read_body':
        this.httpReadBody(id, args)
        return
      case 'plugin:http|fetch_cancel':
      case 'plugin:http|fetch_cancel_body':
        this.resolve(id, true, null)
        return
      case 'get_app_uptime':
        this.resolve(id, true, Math.floor((Date.now() - this.uptimeStart) / 1000))
        return
      case 'get_verge_config': {
        const view = this.readJsonFile(this.vergeConfigPath)
        // The stored flags record intent; while the extension owns the tunnel
        // they can lag behind (a failed call, a stale file). Report the real
        // state so the switch cannot read "off" while traffic is proxied.
        if (this.vpnActive()) {
          view['enable_tun_mode'] = true
        }
        this.resolve(id, true, view)
        return
      }
      case 'patch_verge_config': {
        // The UI sends { payload: {...} }; older callers used { config: {...} }.
        const raw = args['payload'] !== undefined ? args['payload'] : args['config']
        const patch = raw as Record<string, Object>
        const store = this.readJsonFile(this.vergeConfigPath)
        if (patch !== undefined) {
          for (const k of Object.keys(patch)) store[k] = patch[k]
        }
        this.writeJsonFile(this.vergeConfigPath, store)
        // The desktop backend applies these switches as side effects; without
        // them the UI flips a toggle while the core never starts.
        //
        // HarmonyOS has no system-wide proxy setting third-party apps can
        // change, so "系统代理" cannot route anything on its own: the VPN
        // extension (虚拟网卡模式) is the only mechanism that captures other
        // apps' traffic. Map both switches onto it — either one on means the
        // tunnel runs, both off means it stops.
        if (patch !== undefined &&
          (patch['enable_system_proxy'] !== undefined || patch['enable_tun_mode'] !== undefined)) {
          const wantProxy = store['enable_system_proxy'] === true || store['enable_tun_mode'] === true
          if (wantProxy) {
            if (patch['enable_system_proxy'] === true && patch['enable_tun_mode'] === undefined) {
              this.emit('verge://notice-message',
                ['info', '鸿蒙没有系统级代理，已通过虚拟网卡（TUN）接管流量'])
            }
            this.startVpn()
          } else {
            this.stopVpn()
          }
        }
        this.emit('verge://refresh-verge-config', '')
        this.resolve(id, true, null)
        return
      }
      case 'get_profiles': {
        // The UI asks for profiles right after load; resume the core here so a
        // failed startup attempt still gets one retry once the page is alive.
        this.ensureCore()
        const store = this.readProfilesStore()
        const cur = store['current']
        const current = typeof cur === 'string' && cur.length > 0 ? cur : null
        const view: ProfilesView = { current, items: this.items(store) }
        this.resolve(id, true, view)
        return
      }
      case 'patch_profiles_config': {
        const patch = args['profiles'] as Record<string, Object>
        if (patch !== undefined) {
          // The UI patches one field at a time (e.g. only `current` when a
          // profile is activated), so merge into the stored config instead of
          // replacing it — replacing would drop the imported items.
          const store = this.readProfilesStore()
          const previous = store['current']
          for (const k of Object.keys(patch)) store[k] = patch[k]
          this.saveProfilesStore(store)
          if (patch['current'] !== undefined && patch['current'] !== previous) {
            this.restartCore()
          }
        }
        this.emit('verge://refresh-profiles', '')
        const outcome: ValidationView = { status: 'valid', errors: new Array<Object>() }
        this.resolve(id, true, outcome)
        return
      }
      case 'create_profile': {
        const item = args['item'] as Record<string, Object>
        const fileData = args['fileData']
        if (item !== undefined) {
          const uid = item['uid'] as string
          if (fileData !== null && fileData !== undefined) {
            this.writeTextFile(this.profilePath(uid), String(fileData))
          }
          const store = this.readProfilesStore()
          const items = this.items(store)
          items.push(item)
          store['items'] = items
          this.saveProfilesStore(store)
        }
        this.emit('verge://refresh-profiles', '')
        this.resolve(id, true, null)
        return
      }
      case 'import_profile': {
        const url = this.str(args, 'url', '')
        if (url.length === 0) {
          this.resolve(id, false, 'import_profile: missing url')
          return
        }
        const uid = util.generateRandomUUID(true)
        const outPath = this.profilePath(uid)
        this.fetchSubscription(id, url, outPath, () => {
          // Runs after a successful fetch: register the profile item.
          const store = this.readProfilesStore()
          const item: ProfileItemView = {
            uid,
            type: 'remote',
            name: this.urlName(url),
            url,
            updated: Math.floor(Date.now() / 1000),
          }
          const items = this.items(store)
          items.push(item)
          // items() hands back a fresh array when the store has none yet, so it
          // must be written back before saving.
          store['items'] = items
          // First import becomes the active profile, so the core has something
          // to load without an extra tap.
          const current = store['current']
          const autoActivated = typeof current !== 'string' || current.length === 0
          if (autoActivated) store['current'] = uid
          this.saveProfilesStore(store)
          hilog.info(DOMAIN, TAG, 'import_profile saved items=%{public}d', items.length)
          this.emit('verge://refresh-profiles', '')
          if (autoActivated) {
            this.emit('verge://refresh-clash-config', '')
            this.startCore()
          }
        })
        return
      }
      case 'update_profile': {
        const uid = this.str(args, 'index', '')
        const item = this.findItem(this.readProfilesStore(), uid)
        if (item === null || typeof item['url'] !== 'string') {
          this.resolve(id, false, 'update_profile: profile not found')
          return
        }
        const url = item['url'] as string
        const outPath = this.profilePath(uid)
        this.fetchSubscription(id, url, outPath, () => {
          item['updated'] = Math.floor(Date.now() / 1000)
          this.saveProfilesStore(this.readProfilesStore())
          this.emit('verge://refresh-profiles', '')
        })
        return
      }
      case 'delete_profile': {
        const uid = this.str(args, 'index', '')
        const store = this.readProfilesStore()
        const items = this.items(store)
        const idx = items.findIndex((it) => (it as Record<string, Object>)['uid'] === uid)
        if (idx >= 0) {
          items.splice(idx, 1)
          try {
            fs.unlinkSync(this.profilePath(uid))
          } catch (e) {
            // file may not exist
          }
          if (store['current'] === uid) store['current'] = ''
          this.saveProfilesStore(store)
        }
        this.emit('verge://refresh-profiles', '')
        this.resolve(id, true, null)
        return
      }
      case 'reorder_profile': {
        const activeId = this.str(args, 'activeId', '')
        const overId = this.str(args, 'overId', '')
        const store = this.readProfilesStore()
        const items = this.items(store)
        const from = items.findIndex((it) => (it as Record<string, Object>)['uid'] === activeId)
        const to = items.findIndex((it) => (it as Record<string, Object>)['uid'] === overId)
        if (from >= 0 && to >= 0 && from !== to) {
          const moved = items.splice(from, 1)[0]
          items.splice(to, 0, moved)
          this.saveProfilesStore(store)
        }
        this.emit('verge://refresh-profiles', '')
        this.resolve(id, true, null)
        return
      }
      case 'view_profile': {
        const uid = this.str(args, 'index', '')
        const store = this.readProfilesStore()
        if (this.findItem(store, uid) !== null) {
          store['current'] = uid
          this.saveProfilesStore(store)
          if (this.coreAvailable()) this.restartCore()
          else this.startCore()
        }
        this.emit('verge://refresh-clash-config', '')
        this.resolve(id, true, null)
        return
      }
      case 'read_profile_file': {
        const uid = this.str(args, 'index', '')
        this.resolve(id, true, this.readTextFile(this.profilePath(uid)))
        return
      }
      case 'save_profile_file': {
        const uid = this.str(args, 'index', '')
        const content = args['fileData']
        if (typeof content === 'string') this.writeTextFile(this.profilePath(uid), content)
        const outcome: ValidationView = { status: 'valid', errors: new Array<Object>() }
        this.resolve(id, true, outcome)
        return
      }
      case 'enhance_profiles': {
        const outcome: ValidationView = { status: 'valid', errors: new Array<Object>() }
        this.resolve(id, true, outcome)
        return
      }
      case 'get_proxy_view':
        this.resolve(id, true, this.proxyViewPayload())
        return
      case 'test_delay': {
        const url = this.str(args, 'url', '')
        // Must not run on the dispatcher thread: probing a node holds the
        // connection until the upstream answers, and coreRestGet is a blocking
        // ureq call. Doing it synchronously froze the whole ArkWeb UI (taps on
        // the site-test row produced no visible reaction). Resolve later.
        this.testDelayAsync(url, id)
        return
      }
      case 'probe_listener': {
        const running = this.coreAvailable()
        const listener: ListenerOutcomeView = {
          ok: running,
          listener: null,
        }
        if (running) {
          const detail: ListenerDetailView = {
            listening: true,
            address: '127.0.0.1',
            port: DEFAULT_MIXED_PORT,
          }
          listener.listener = detail
        }
        this.resolve(id, true, listener)
        return
      }
      case 'patch_clash_mode': {
        const raw = this.str(args, 'payload', DEFAULT_CLASH_MODE).toLowerCase()
        const mode = (raw === 'global' || raw === 'direct' || raw === 'rule') ? raw : DEFAULT_CLASH_MODE
        // Persist first: the restart below regenerates runtime.yaml from the
        // profile, and applyPersistedMode() reads this value back.
        this.proxiesCache = {}
        const cfg = this.readJsonFile(this.vergeConfigPath)
        cfg['clash_mode'] = mode
        this.writeJsonFile(this.vergeConfigPath, cfg)
        // Apply live so the switch takes effect even if no restart is needed.
        this.applyPersistedMode()
        if (this.coreAvailable()) {
          // Push to the running core directly (PATCH /configs) — cheaper than a
          // restart and it keeps existing connections' group selection.
          try {
            const body = `{"mode":"${mode}"}`
            bridge.coreRestApply('PATCH', '/configs', body)
          } catch (e) {
            hilog.warn(DOMAIN, TAG, 'rest apply mode failed: %{public}s', JSON.stringify(e))
            this.restartCore()
          }
          // GLOBAL starts on DIRECT; switching to global must point it at a
          // real node or the whole device silently goes direct.
          this.ensureGlobalNode()
        }
        this.emit('verge://refresh-clash-config', '')
        this.emit('verge://refresh-proxies', '')
        this.resolve(id, true, null)
        return
      }
      case 'patch_clash_config': {
        // P2: regenerate from the active profile (patch payload not yet
        // merged — see P4 TODO in the handover doc).
        if (this.coreAvailable()) this.restartCore()
        this.resolve(id, true, null)
        return
      }
      case 'restart_core':
        this.restartCore()
        this.resolve(id, true, null)
        return
      case 'get_system_info': {
        const info: SystemInfoView = {
          system_name: 'HarmonyOS',
          system_version: '5.0',
          system_kernel_version: '',
          system_arch: 'aarch64',
          app_version: '0.1.0-ohos',
          app_core_mode: this.coreAvailable() ? 'sidecar' : 'none',
          app_is_admin: true,
        }
        this.resolve(id, true, info)
        return
      }
      case 'get_clash_info': {
        const info: Record<string, Object> = {}
        info['mixed_port'] = DEFAULT_MIXED_PORT
        info['port'] = 0
        info['socks_port'] = 0
        info['redir_port'] = 0
        info['tproxy_port'] = 0
        info['server'] = '127.0.0.1:9090'
        info['secret'] = ''
        this.resolve(id, true, info)
        return
      }
      case 'get_runtime_config':
        this.resolve(id, true, this.restConfigs())
        return
      case 'get_runtime_yaml': {
        const yaml = this.readTextFile(this.runtimeConfigPath)
        this.resolve(id, true, yaml.length > 0 ? yaml : null)
        return
      }
      case 'get_runtime_logs': {
        const logs: Record<string, Object> = {}
        this.resolve(id, true, logs)
        return
      }
      case 'get_sys_proxy': {
        const cfg = this.readJsonFile(this.vergeConfigPath)
        const sp: Record<string, Object> = {}
        sp['enable'] = cfg['enable_system_proxy'] === true
        sp['server'] = `127.0.0.1:${DEFAULT_MIXED_PORT}`
        sp['bypass'] = ''
        this.resolve(id, true, sp)
        return
      }
      case 'get_auto_proxy': {
        const ap: Record<string, Object> = {}
        ap['enable'] = false
        ap['url'] = ''
        this.resolve(id, true, ap)
        return
      }
      case 'take_discarded_keys_notice':
        this.resolve(id, true, null)
        return
      case 'plugin:mihomo|get_base_config':
        this.resolve(id, true, this.baseConfigPayload())
        return
      case 'plugin:mihomo|get_rules':
      case 'plugin:mihomo|get_rule_providers':
      case 'plugin:mihomo|get_providers_proxies': {
        const path = cmd === 'plugin:mihomo|get_rules'
          ? '/rules'
          : cmd === 'plugin:mihomo|get_rule_providers' ? '/providers/rules' : '/providers/proxies'
        if (!this.coreAvailable()) {
          const emptyRules: Record<string, Object> = { 'rules': [] }
          this.resolve(id, true, emptyRules)
          return
        }
        try {
          const body = JSON.parse(bridge.coreRestGet(path)) as Record<string, Object>
          this.resolve(id, true, body)
        } catch (e) {
          this.resolve(id, false, `core rest ${path} failed`)
        }
        return
      }
      case 'plugin:mihomo|update_rule_provider':
      case 'plugin:mihomo|clear_all_ws_connections':
        this.resolve(id, true, null)
        return
      case 'plugin:mihomo|delay_proxy_by_name': {
        // The current-proxy card's 延迟测试 button. Args:
        // { proxyName, testUrl, timeout } → milliseconds (0 = timeout).
        const name = this.str(args, 'proxyName', '')
        const url = this.str(args, 'testUrl', 'http://cp.cloudflare.com/generate_204')
        const timeoutArg = args['timeout']
        const timeoutMs = typeof timeoutArg === 'number' ? timeoutArg as number : 5000
        if (!this.coreAvailable()) {
          this.resolve(id, false, 'core is not running')
          return
        }
        this.resolve(id, true, this.delayOf(name, url, timeoutMs))
        return
      }
      case 'plugin:mihomo|get_version': {
        const emptyVersion: CoreVersionView = { version: '', meta: true }
        if (!this.coreAvailable()) {
          this.resolve(id, true, emptyVersion)
          return
        }
        try {
          const body = JSON.parse(bridge.coreRestGet('/version')) as Record<string, Object>
          this.resolve(id, true, body)
        } catch (e) {
          this.resolve(id, true, emptyVersion)
        }
        return
      }
      case 'plugin:mihomo|get_connections': {
        const emptyConns: CoreConnectionsView = {
          downloadTotal: 0,
          uploadTotal: 0,
          connections: new Array<Object>(),
        }
        if (!this.coreAvailable()) {
          this.resolve(id, true, emptyConns)
          return
        }
        try {
          const body = JSON.parse(bridge.coreRestGet('/connections')) as Record<string, Object>
          const conns = body['connections']
          if (conns === null || conns === undefined) body['connections'] = new Array<Object>()
          this.resolve(id, true, body)
        } catch (e) {
          this.resolve(id, true, emptyConns)
        }
        return
      }
      case 'plugin:mihomo|select_node_for_group': {
        const group = this.str(args, 'groupName', '')
        const node = this.str(args, 'node', '')
        if (!this.coreAvailable() || group.length === 0) {
          this.resolve(id, false, 'core is not running')
          return
        }
        try {
          // mihomo expects a PUT with {"name": "<proxy>"}.
          const rc = bridge.coreRestApply('PUT', `/proxies/${encodeURIComponent(group)}`,
            `{"name":${JSON.stringify(node)}}`)
          if (rc !== 0) throw new Error(bridge.lastError())
          // The cached table still holds the previous `now`, which would make
          // the next site test probe the wrong node.
          this.proxiesCache = {}
          this.resolve(id, true, null)
        } catch (e) {
          this.resolve(id, false, `select ${group} → ${node} failed`)
        }
        return
      }
      case 'plugin:mihomo|reload_config':
        if (this.coreAvailable()) this.restartCore()
        this.resolve(id, true, null)
        return
      case 'get_pending_failures':
        this.resolve(id, true, new Array<Object>())
        return
      case 'get_sidecar_failure':
        this.resolve(id, true, null)
        return
      case 'get_app_dir':
        this.resolve(id, true, this.filesDir)
        return
      case 'get_system_hostname':
        this.resolve(id, true, '')
        return
      case 'get_embedded_server_port':
        this.resolve(id, true, 0)
        return
      case 'get_runtime_proxy_chain_config':
        this.resolve(id, true, '')
        return
      case 'download_icon_cache':
        this.resolve(id, true, '')
        return
      case 'check_media_unlock_item':
        this.resolve(id, true, null)
        return
      case 'take_dns_override_notice':
      case 'take_service_repair_notice':
        this.resolve(id, true, false)
        return
      case 'validate_dns_config': {
        const outcome: ValidationView = { status: 'valid', errors: new Array<Object>() }
        this.resolve(id, true, outcome)
        return
      }
      case 'vpn_start':
        this.startVpn()
        this.resolve(id, true, null)
        return
      case 'vpn_stop':
        this.stopVpn()
        this.resolve(id, true, null)
        return
      case 'vpn_status':
        this.resolve(id, true, this.readTextFile(this.vpnStatusPath))
        return
      default:
        // Desktop-only / unimplemented commands: tolerate with null.
        this.resolve(id, true, null)
        return
    }
  }

  // ---------- Tauri http plugin (IP-info card) ----------

  /** Completed response waiting for the UI's fetch_send / fetch_read_body. */
  private httpResponses: Map<string, HttpStagedResponse> = new Map()
  private httpRidSeq: number = 0
  /** How many body chunks each rid has already handed to the reader. */
  private httpBodyServed: Map<string, number> = new Map()

  /**
   * Tauri http-plugin one-shot fetch (`plugin:http|fetch`).
   *
   * The desktop plugin streams the body in chunks; here we perform the whole
   * request up front and stage the result, which the UI's Response shim then
   * reads back through `fetch_send` (metadata) and `fetch_read_body` (bytes).
   * This is what the IP-info card rides on — without it every lookup dies in
   * `Cannot destructure property 'status'`.
   */
  private httpFetch(id: string, args: Record<string, Object>): void {
    const cfg = args['clientConfig'] as Record<string, Object>
    if (cfg === undefined || cfg === null) {
      this.resolve(id, false, 'plugin:http|fetch: missing clientConfig')
      return
    }
    const url = typeof cfg['url'] === 'string' ? cfg['url'] as string : ''
    const method = typeof cfg['method'] === 'string' ? (cfg['method'] as string) : 'GET'
    if (url.length === 0) {
      this.resolve(id, false, 'plugin:http|fetch: missing url')
      return
    }
    const headerList = Array.isArray(cfg['headers']) ? cfg['headers'] as Array<Object> : []
    const extraHeaders: Record<string, string> = {}
    for (const h of headerList) {
      const pair = h as Array<string>
      if (Array.isArray(pair) && pair.length >= 2 && typeof pair[0] === 'string') {
        extraHeaders[pair[0]] = String(pair[1])
      }
    }
    if (!extraHeaders['User-Agent'] && !extraHeaders['user-agent']) {
      extraHeaders['User-Agent'] = 'clash-verge-harmony/0.3'
    }
    const req = http.createHttp()
    const options: http.HttpRequestOptions = {
      method: method.toUpperCase() === 'POST'
        ? http.RequestMethod.POST
        : method.toUpperCase() === 'PUT'
          ? http.RequestMethod.PUT
          : method.toUpperCase() === 'DELETE'
            ? http.RequestMethod.DELETE
            : http.RequestMethod.GET,
      header: extraHeaders,
      connectTimeout: 10000,
      readTimeout: 15000,
      usingCache: false,
    }
    // Route through the local core when it is up, so IP lookups report the
    // exit node instead of the phone's direct connection. Without this the
    // card shows the carrier IP even while TUN is proxying everything else
    // (TUN has no system proxy for @ohos.net.http to inherit).
    const requestedProxy = typeof cfg['proxy'] === 'string' ? cfg['proxy'] as string : ''
    if (requestedProxy.length > 0) {
      const hp = this.parseProxyUrl(requestedProxy)
      if (hp !== null) options.usingProxy = hp
    } else if (this.coreRunning() || this.vpnActive()) {
      const hp: http.HttpProxy = { host: '127.0.0.1', port: DEFAULT_MIXED_PORT, exclusionList: new Array<string>() }
      options.usingProxy = hp
    }
    req.request(url, options).then((resp: http.HttpResponse) => {
      req.destroy()
      const code = resp.responseCode
      const headerMap = (resp.header ?? {}) as Record<string, string>
      const headers: Array<Array<string>> = []
      for (const k of Object.keys(headerMap)) headers.push([k, String(headerMap[k])])
      // Encode as real UTF-8: charCodeAt & 0xff corrupts multi-byte text and
      // makes Response.json() fail on any non-ASCII body.
      const bodyBytes: Array<number> = new Array<number>()
      if (typeof resp.result === 'string') {
        const encoded: Uint8Array = new util.TextEncoder().encodeInto(resp.result as string)
        for (let i = 0; i < encoded.length; i++) bodyBytes.push(encoded[i])
      } else if (resp.result !== undefined && resp.result !== null) {
        const buf = resp.result as ArrayBuffer
        const bytes = new Uint8Array(buf)
        for (let i = 0; i < bytes.length; i++) bodyBytes.push(bytes[i])
      }
      // Do NOT append a marker here: the reader peels the last byte off every
      // chunk and treats 1 as "close without enqueueing". The marker is served
      // as its own empty chunk by httpReadBody.
      this.httpRidSeq += 1
      const rid = `ohos${this.httpRidSeq}`
      const staged: HttpStagedResponse = {
        status: code,
        statusText: code === 200 ? 'OK' : '',
        url: url,
        headers: headers,
        body: bodyBytes,
      }
      this.httpResponses.set(rid, staged)
      this.httpBodyServed.set(rid, 0)
      hilog.info(DOMAIN, TAG, 'httpFetch ok url=%{public}s code=%{public}d bytes=%{public}d rid=%{public}s',
        url, code, bodyBytes.length, rid)
      this.resolve(id, true, rid)
    }).catch((e: BusinessError) => {
      req.destroy()
      hilog.warn(DOMAIN, TAG, 'httpFetch %{public}s failed: %{public}s', url, e.message ?? JSON.stringify(e))
      this.resolve(id, false, `HTTP ${method} ${url} failed: ${e.message ?? JSON.stringify(e)}`)
    })
  }

  /** Parse `http://host:port` (or bare `host:port`) into an HttpProxy. */
  private parseProxyUrl(raw: string): http.HttpProxy | null {
    let s = raw.trim()
    const schemeAt = s.indexOf('://')
    if (schemeAt >= 0) s = s.substring(schemeAt + 3)
    const slash = s.indexOf('/')
    if (slash >= 0) s = s.substring(0, slash)
    const colon = s.lastIndexOf(':')
    if (colon <= 0) return null
    const hostPart = s.substring(0, colon)
    const portPart = s.substring(colon + 1)
    const port = Number.parseInt(portPart, 10)
    if (!Number.isFinite(port) || port <= 0) return null
    const proxy: http.HttpProxy = { host: hostPart, port: port, exclusionList: new Array<string>() }
    return proxy
  }

  /** Resolve a staged response's metadata (fetch_send). */
  private httpSend(id: string, args: Record<string, Object>): void {
    const rid = typeof args['rid'] === 'string' ? args['rid'] as string : ''
    hilog.info(DOMAIN, TAG, 'httpSend rid=%{public}s known=%{public}s', rid,
      this.httpResponses.has(rid) ? 'yes' : 'no')
    const staged = this.httpResponses.get(rid)
    if (staged === undefined) {
      this.resolve(id, false, `unknown rid ${rid}`)
      return
    }
    const payload: HttpSendView = {
      status: staged.status,
      statusText: staged.statusText,
      url: staged.url,
      headers: staged.headers,
      rid: rid,
    }
    this.resolve(id, true, payload)
  }

  /** Resolve the staged body bytes + last-chunk marker (fetch_read_body).
   *
   * The UI's Response shim is a *stream* reader. For every reply it does:
   *
   *   i = bytes[len-1]; data = bytes[0..len-2];
   *   if (i === 1) { close(); } else { enqueue(data); }
   *
   * The trailing byte is therefore a per-chunk "last chunk" flag that is peeled
   * off *before* the payload is enqueued. The old implementation appended the
   * flag to the whole body and returned it in one reply; the reader then saw
   * i === 1, closed immediately and discarded the entire payload, so
   * Response.json() always failed with "无法解析 JSON 响应" — exactly the
   * IP-info failure seen on device.
   *
   * Correct framing is two replies:
   *   1. [...body, 0]  → enqueue(body)
   *   2. [1]           → close()
   */
  private httpReadBody(id: string, args: Record<string, Object>): void {
    const rid = typeof args['rid'] === 'string' ? args['rid'] as string : ''
    const staged = this.httpResponses.get(rid)
    if (staged === undefined) {
      this.resolve(id, false, `unknown rid ${rid}`)
      return
    }
    const served = this.httpBodyServed.get(rid) ?? 0
    hilog.info(DOMAIN, TAG, 'httpReadBody rid=%{public}s served=%{public}d bodyLen=%{public}d',
      rid, served, staged.body.length)
    if (served === 0 && staged.body.length > 0) {
      // Data chunk: payload plus a "more coming" flag.
      const chunk: Array<number> = staged.body.slice()
      chunk.push(0)
      this.httpBodyServed.set(rid, 1)
      this.resolve(id, true, chunk)
      return
    }
    // End-of-body chunk: marker only.
    this.httpResponses.delete(rid)
    this.httpBodyServed.delete(rid)
    const end: Array<number> = [1]
    this.resolve(id, true, end)
  }

  // ---------- vpn (P3) ----------

  private vpnWant(): Want {
    return {
      bundleName: BUNDLE_NAME,
      abilityName: VPN_ABILITY,
    }
  }

  private startVpn(): void {
    // Already tunnelling (e.g. the UI just re-read its config): starting the
    // extension again would tear down a working tun for no reason.
    if (this.vpnActive()) {
      hilog.info(DOMAIN, TAG, 'startVpn: tun already active, nothing to do')
      this.emit('verge://run-state-changed', this.runStatePayload())
      return
    }
    // The extension hosts its own mihomo (the fd can only be used in the
    // process that created it), and two cores cannot share the mixed port /
    // external controller — stop this process's core before handing over.
    this.vpnHandover = true
    if (this.coreRunning()) {
      hilog.info(DOMAIN, TAG, 'stopping embedded core before VPN handover')
      this.stopCore()
    }
    // Always regenerate so the extension starts from the active profile.
    this.generateConfig()
    vpnExtension.startVpnExtensionAbility(this.vpnWant()).then(() => {
      this.vpnHandover = false
      hilog.info(DOMAIN, TAG, 'startVpnExtensionAbility ok')
      this.emit('verge://run-state-changed', this.runStatePayload())
    }).catch((e: BusinessError) => {
      this.vpnHandover = false
      hilog.error(DOMAIN, TAG, 'start failed: %{public}s', e.message)
      // The system can reject this call while the ability is already running
      // or still starting; if the tunnel did come up, the error is harmless
      // and tearing the toggles down would only desynchronise the UI.
      if (this.vpnActive()) {
        hilog.info(DOMAIN, TAG, 'start reported failure but tun is up')
        this.emit('verge://run-state-changed', this.runStatePayload())
        return
      }
      // The extension did not start (permission denied, no VPN dialog on this
      // image, ...): revert the toggles so the UI does not claim TUN is on,
      // and bring the in-process core back.
      const store = this.readJsonFile(this.vergeConfigPath)
      store['enable_tun_mode'] = false
      store['enable_system_proxy'] = false
      this.writeJsonFile(this.vergeConfigPath, store)
      this.startCore()
      this.emit('verge://refresh-verge-config', '')
      this.emit('verge://notice-message', ['error', `VPN start failed: ${e.message}`])
    })
  }

  private stopVpn(): void {
    vpnExtension.stopVpnExtensionAbility(this.vpnWant()).then(() => {
      hilog.info(DOMAIN, TAG, 'stopVpnExtensionAbility ok')
      // The tun fd died with the extension; restore the in-process core so
      // delay tests, the proxy view and profile management keep working.
      this.startCore()
      this.emit('verge://run-state-changed', this.runStatePayload())
    }).catch((e: BusinessError) => {
      hilog.error(DOMAIN, TAG, 'stop failed: %{public}s', e.message)
      this.startCore()
    })
  }

  /** Restart the tunnel so it picks up a changed profile. */
  private restartVpn(): void {
    vpnExtension.stopVpnExtensionAbility(this.vpnWant()).then(() => {
      this.startVpn()
    }).catch(() => {
      this.startVpn()
    })
  }

  // ---------- core queries ----------

  /**
   * mihomo `/proxies/{node}/delay`. `name` must be a concrete proxy — groups
   * are not valid path segments (mihomo answers 404), which is why the old
   * `{group}/{node}` path made every website test report Timeout.
   */
  private delayOf(name: string, url: string, timeoutMs: number): number {
    if (name.length === 0) return 0
    try {
      const path = `/proxies/${encodeURIComponent(name)}/delay?url=${encodeURIComponent(url)}&timeout=${timeoutMs}`
      const raw = bridge.coreRestGet(path)
      if (raw.length === 0) {
        hilog.warn(DOMAIN, TAG, 'delay REST empty for %{public}s: %{public}s', name, bridge.lastError())
        return 0
      }
      const resp = JSON.parse(raw) as Record<string, Object>
      const delay = resp['delay']
      return typeof delay === 'number' ? delay as number : 0
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'delay %{public}s failed: %{public}s', name, JSON.stringify(e))
      return 0
    }
  }

  /** Follow `now` through nested selector groups down to a real proxy name. */
  private resolveNode(proxies: Record<string, Object>, start: string): string {
    let cur = start
    for (let i = 0; i < 8; i++) {
      const p = proxies[cur] as Record<string, Object>
      if (p === undefined || p === null) return cur
      if (p['all'] === undefined) return cur
      const now = p['now']
      if (typeof now !== 'string' || now.length === 0) return ''
      cur = now
    }
    return cur
  }

  /**
   * Website-test probe: the UI's 网站测试 card asks `test_delay` for a URL and
   * renders the returned milliseconds as Timeout when it is 0. Test the node
   * each selector group currently points at.
   */
  /**
   * Delay of the currently effective exit, measured against `url`.
   *
   * The old version walked *every* selector and probed each one serially. With
   * 28 groups and a 5 s per-probe timeout that is up to ~140 s of blocking work
   * on the dispatcher thread, so the site-test buttons appeared dead: the tap
   * landed, the reply never came. Only the group that actually decides the exit
   * needs probing, and the caller must not block on it.
   */
  private effectiveGroup(): string {
    if (this.persistedMode() === 'global') return 'GLOBAL'
    // Rule mode: the first top-level selector that is not DIRECT/REJECT governs
    // the default route; fall back to any selector that currently has a node.
    try {
      const raw = bridge.coreRestGet('/proxies')
      if (raw.length === 0) return ''
      const proxies = (JSON.parse(raw) as Record<string, Object>)['proxies'] as Record<string, Object>
      for (const key of Object.keys(proxies)) {
        if (key === 'GLOBAL') continue
        const p = proxies[key] as Record<string, Object>
        if (p['all'] === undefined) continue
        const now = p['now']
        if (typeof now !== 'string' || now.length === 0) continue
        const node = this.resolveNode(proxies, now)
        if (node.length === 0 || node === 'REJECT') continue
        return key
      }
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'effectiveGroup failed: %{public}s', JSON.stringify(e))
    }
    return ''
  }

  /**
   * Asynchronous delay probe for the site-test rows.
   *
   * Uses @ohos.net.http against the core's own controller rather than
   * coreRestGet: that is a blocking ureq call on the dispatcher thread, and
   * while it waits the ArkWeb UI cannot repaint or handle taps — which is what
   * made the site-test buttons look unclickable.
   */
  private testDelayAsync(url: string, id: string): void {
    const controller = this.controllerAddress()
    if (controller.length === 0 || !this.coreAvailable()) {
      this.resolve(id, true, -1)
      return
    }
    const secret = this.controllerSecret()
    const base = `http://${controller}`
    const headers: Record<string, string> = { 'Authorization': `Bearer ${secret}` }

    const getJson = (path: string, done: (body: string) => void): void => {
      const req = http.createHttp()
      req.request(`${base}${path}`, {
        method: http.RequestMethod.GET,
        header: headers,
        connectTimeout: 5000,
        readTimeout: 8000,
        usingCache: false,
        usingProxy: false,
      } as http.HttpRequestOptions).then((resp: http.HttpResponse) => {
        req.destroy()
        done(typeof resp.result === 'string' ? resp.result as string : '')
      }).catch((e: BusinessError) => {
        req.destroy()
        hilog.warn(DOMAIN, TAG, 'testDelayAsync GET %{public}s failed: %{public}s', path,
          e.message ?? JSON.stringify(e))
        done('')
      })
    }

    // Step 1: read the proxy table (cache hit avoids the round-trip).
    if (Object.keys(this.proxiesCache).length > 0) {
      this.probeDelay(base, headers, url, id)
      return
    }
    getJson('/proxies', (body: string) => {
      if (body.length > 0) {
        try {
          const parsed = JSON.parse(body) as Record<string, Object>
          const p = parsed['proxies']
          if (p !== undefined && p !== null) this.proxiesCache = p as Record<string, Object>
        } catch (e) {
          this.proxiesCache = {}
        }
      }
      this.probeDelay(base, headers, url, id)
    })
  }

  /** Step 2: probe the effective exit node and resolve the pending invoke. */
  private probeDelay(
    base: string,
    headers: Record<string, string>,
    url: string,
    id: string
  ): void {
    const node = this.effectiveExitNode()
    if (node.length === 0) {
      this.resolve(id, true, -1)
      return
    }
    const path = `/proxies/${encodeURIComponent(node)}/delay?url=${encodeURIComponent(url)}&timeout=3000`
    const req = http.createHttp()
    req.request(`${base}${path}`, {
      method: http.RequestMethod.GET,
      header: headers,
      connectTimeout: 5000,
      readTimeout: 8000,
      usingCache: false,
      usingProxy: false,
    } as http.HttpRequestOptions).then((resp: http.HttpResponse) => {
      req.destroy()
      // The UI treats -1 as "untested" and >=0 as a reading; a timeout must
      // not be reported as 0 ms, which reads as a real (perfect) latency.
      let delay = -1
      if (typeof resp.result === 'string') {
        try {
          const o = JSON.parse(resp.result as string) as Record<string, Object>
          const d = o['delay']
          if (typeof d === 'number' && (d as number) > 0) delay = d as number
        } catch (e) {
          delay = -1
        }
      }
      hilog.info(DOMAIN, TAG, 'probeDelay node=%{public}s url=%{public}s delay=%{public}d', node, url, delay)
      this.resolve(id, true, delay)
    }).catch((e: BusinessError) => {
      req.destroy()
      hilog.warn(DOMAIN, TAG, 'probeDelay failed: %{public}s', e.message ?? JSON.stringify(e))
      this.resolve(id, true, 0)
    })
  }

  /** `host:port` of the core controller from the generated runtime config. */
  private controllerAddress(): string {
    const yaml = this.readTextFile(this.runtimeConfigPath)
    if (yaml.length === 0) return ''
    const m = yaml.match(/^external-controller:\s*['"]?([^'"\n\r]+)['"]?/m)
    return m !== null && m.length > 1 ? m[1].trim() : ''
  }

  private controllerSecret(): string {
    const yaml = this.readTextFile(this.runtimeConfigPath)
    if (yaml.length === 0) return ''
    const m = yaml.match(/^secret:\s*['"]?([^'"\n\r]*)['"]?/m)
    return m !== null && m.length > 1 ? m[1].trim() : ''
  }

  /** Filled by testDelayAsync's /proxies fetch. */
  private proxiesCache: Record<string, Object> = {}

  /** Group that decides the default route. */
  private effectiveGroupCached(): string {
    const proxies = this.proxiesCache
    for (const key of Object.keys(proxies)) {
      if (key === 'GLOBAL') continue
      const p = proxies[key] as Record<string, Object>
      if (p === undefined || p === null || p['all'] === undefined) continue
      const now = p['now']
      if (typeof now !== 'string' || now.length === 0) continue
      const node = this.resolveNode(proxies, now)
      if (node.length === 0 || node === 'REJECT') continue
      return key
    }
    return ''
  }

  /** Concrete exit node, following group -> group references. */
  private effectiveExitNode(): string {
    const proxies = this.proxiesCache
    if (Object.keys(proxies).length === 0) return ''
    let group = 'GLOBAL'
    if (this.persistedMode() !== 'global') {
      group = this.effectiveGroupCached()
      if (group.length === 0) return ''
    }
    const g = proxies[group] as Record<string, Object>
    if (g === undefined || g === null) return ''
    const now = g['now']
    if (typeof now !== 'string' || now.length === 0) return ''
    const node = this.resolveNode(proxies, now)
    return node === 'REJECT' ? '' : node
  }



  private urlName(url: string): string {
    try {
      // Drop query/fragment and trailing slashes so the card shows a stable
      // name instead of "<id>?token=…".
      const clean = url.split('#')[0].split('?')[0].replace(/\/+$/, '')
      const last = clean.split('/').pop()
      return last !== undefined && last.length > 0 ? last : url
    } catch (e) {
      return url
    }
  }
}
