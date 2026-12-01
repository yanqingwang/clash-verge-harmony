/**
 * VergeVpnAbility.ets — P3 VPN data plane (VpnExtensionAbility).
 *
 * Creates the system TUN, hands its fd to the mihomo sidecar via
 * `tun.file-descriptor` (mihomo listener/sing_tun supports external fds),
 * and supervises the core while the VPN is up.
 *
 * Loop avoidance: `blockedApplications: [own bundle]` keeps every process of
 * this app — including the sidecar core child (same UID) — off the tunnel, so
 * core outbound dials go direct without cross-process socket protection.
 *
 * Process model: the core runs in THIS extension process. The UI process
 * reaches it through the external-controller REST (the Rust bridge's rest_get
 * falls back to the address in the last runtime config). Status is published
 * to `filesDir/verge-vpn-status.txt` and read by the UI dispatcher.
 *
 * Runtime verification requires a real device or a DevEco emulator with the
 * vpndialog component (see handover doc §未验证).
 */
import VpnExtensionAbility from '@ohos.app.ability.VpnExtensionAbility'
import Want from '@ohos.app.ability.Want'
import { fileIo as fs } from '@kit.CoreFileKit'
import connection from '@ohos.net.connection'
import vpnExtension from '@ohos.net.vpnExtension'
import bridge from 'libentry.so'
import { hilog } from '@kit.PerformanceAnalysisKit'

const TAG = 'VergeVpnAbility'
const BUNDLE_NAME = 'io.github.clashverge.ai'
const IPV4_ADDRESS = '172.19.0.1'
const IPV4_PREFIX = 30
const IPV4_FAMILY = 1
const DNS4 = '172.19.0.2'
const STATUS_FILE = 'verge-vpn-status.txt'
const SUPERVISOR_INTERVAL_MS = 10000

export default class VergeVpnAbility extends VpnExtensionAbility {
  private vpnConnection: vpnExtension.VpnConnection | null = null
  private supervisorToken = 0

  private writeStatus(status: string): void {
    try {
      const path = `${this.context.filesDir}/${STATUS_FILE}`
      const file = fs.openSync(
        path,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC,
      )
      try {
        fs.writeSync(file.fd, status)
      } finally {
        fs.closeSync(file)
      }
    } catch (e) {
      hilog.warn(0x0666, TAG, 'status', 'write failed: %{public}s', JSON.stringify(e))
    }
  }

  private readStatus(): string {
    try {
      const path = `${this.context.filesDir}/${STATUS_FILE}`
      if (!fs.accessSync(path)) return ''
      return fs.readTextSync(path)
    } catch (e) {
      return ''
    }
  }

  /** Remove a previously appended top-level `tun:` block (end of file). */
  private stripTunBlock(yaml: string): string {
    const lines = yaml.split('\n')
    const out: string[] = []
    let inTun = false
    for (const line of lines) {
      if (/^tun:/.test(line)) {
        inTun = true
        continue
      }
      if (inTun) {
        if (/^\S/.test(line)) inTun = false
        else continue
      }
      out.push(line)
    }
    return out.join('\n')
  }

  /** Drop top-level scalar keys (and their nested block) by name. */
  private stripTopLevel(yaml: string, keys: string[]): string {
    const lines = yaml.split('\n')
    const out: string[] = []
    let drop = false
    for (const line of lines) {
      if (/^\S/.test(line)) {
        drop = false
        const colon = line.indexOf(':')
        if (colon > 0) {
          const key = line.substring(0, colon).trim()
          if (keys.indexOf(key) >= 0) {
            drop = true
            continue
          }
        }
      } else if (drop) {
        // indented continuation of the dropped key
        continue
      }
      out.push(line)
    }
    return out.join('\n')
  }

  private writeText(path: string, text: string): void {
    const file = fs.openSync(
      path,
      fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC,
    )
    try {
      fs.writeSync(file.fd, text)
    } finally {
      fs.closeSync(file)
    }
  }

  private startCoreWithTun(fd: number): number {
    const coreDir = `${this.context.filesDir}/clash`
    const runtimePath = `${coreDir}/runtime.yaml`
    try {
      fs.mkdirSync(coreDir, true)
    } catch (e) {
      // dir exists
    }
    let yaml = ''
    try {
      if (fs.accessSync(runtimePath)) yaml = fs.readTextSync(runtimePath)
    } catch (e) {
      // regenerate below
    }
    if (yaml.trim().length === 0) {
      yaml = [
        'mixed-port: 7890',
        'allow-lan: false',
        'mode: rule',
        'log-level: info',
        'external-controller: 127.0.0.1:9090',
      ].join('\n')
    }
    yaml = this.stripTunBlock(yaml)
    // This extension is a *different process* from the UI, and mihomo's
    // shutdown only closes the tun listener — the UI process's 7890/9090 stay
    // bound for the lifetime of that process. Binding the same addresses here
    // would fail silently and the VPN core would be unreachable, so the
    // tunnel core gets its own local ports. The UI reaches it through the
    // external-controller recorded in this file (rest_by_runtime_config).
    yaml = this.stripTopLevel(yaml, [
      'mixed-port', 'port', 'socks-port', 'redir-port', 'tproxy-port',
      'external-controller', 'external-controller-tls',
    ])
    yaml += [
      '',
      'mixed-port: 7891',
      'external-controller: 127.0.0.1:9091',
      '',
      'tun:',
      '  enable: true',
      `  file-descriptor: ${fd}`,
      // gvisor is userspace: the "system" stack needs to create sockets bound
      // to the tun interface, which the app sandbox does not permit.
      '  stack: gvisor',
      '  auto-route: false',
      // The system VPN already installed the default route; asking mihomo to
      // add its own (auto-route) would fight it.
      '  auto-detect-interface: false',
      '  dns-hijack:',
      '  - any:53',
    ].join('\n')
    this.writeText(runtimePath, yaml)
    // In-process core (c-shared libverge_mihomo.so); HarmonyOS denies
    // execve of app-owned files, so this extension process hosts it.
    return bridge.coreStartEmbedded(runtimePath, coreDir)
  }

  async onCreate(want: Want): Promise<void> {
    this.vpnConnection = vpnExtension.createVpnConnection(this.context)
    const supervisorToken = ++this.supervisorToken
    this.writeStatus('starting')
    try {
      const addresses: Array<connection.LinkAddress> = [
        {
          address: { address: IPV4_ADDRESS, family: IPV4_FAMILY },
          prefixLength: IPV4_PREFIX,
        },
      ]
      const routes: Array<connection.RouteInfo> = [
        {
          interface: '',
          destination: {
            address: { address: '0.0.0.0', family: IPV4_FAMILY },
            prefixLength: 0,
          },
          gateway: { address: '', family: IPV4_FAMILY },
          hasGateway: false,
          isDefaultRoute: true,
        },
      ]
      const fd = await this.vpnConnection.create({
        addresses,
        routes,
        dnsAddresses: [DNS4],
        mtu: 9000,
        isIPv4Accepted: true,
        isIPv6Accepted: false,
        isInternal: false,
        isBlocking: false,
        blockedApplications: [BUNDLE_NAME],
      })
      const rc = this.startCoreWithTun(fd)
      if (rc !== 0) {
        throw new Error(`coreStartEmbedded rc=${rc} (${bridge.lastError()})`)
      }
      // rc == 0 only means mihomo parsed the config; verify the tunnel is
      // really up (TUN listeners can fail without failing the parse). Never
      // leave the VPN blackholing traffic when the core is not reading it.
      const verdict = await this.waitTun()
      if (verdict.length > 0) {
        throw new Error(`core started but tun is not up: ${verdict}`)
      }
      this.writeStatus('started')
      hilog.info(0x0666, TAG, 'vpn started fd=%{public}d', fd)

      // Supervisor: auto-restart the core if it dies while the VPN is up.
      const self = this
      const interval = setInterval(() => {
        if (self.supervisorToken !== supervisorToken) {
          clearInterval(interval)
          return
        }
        if (self.readStatus() !== 'started') {
          clearInterval(interval)
          return
        }
        try {
          if (bridge.coreIsRunningEmbedded() <= 0) {
            hilog.warn(0x0666, TAG, 'vpn core died; restarting with fd=%{public}d', fd)
            const rr = self.startCoreWithTun(fd)
            if (rr !== 0) self.writeStatus(`failed:restart rc=${rr}`)
          }
        } catch (e) {
          hilog.warn(0x0666, TAG, 'vpn supervisor error: %{public}s', self.errText(e))
        }
      }, SUPERVISOR_INTERVAL_MS)
    } catch (e) {
      const msg = this.errText(e)
      // Tear the tun down: a live VPN device without a reader silently drops
      // every app's traffic instead of failing the start visibly.
      try {
        await this.vpnConnection?.destroy()
      } catch (destroyError) {
        // already torn down
      }
      this.vpnConnection = null
      this.writeStatus(`failed:${msg}`)
      hilog.error(0x0666, TAG, 'vpn onCreate failed: %{public}s', msg)
      throw new Error(msg)
    }
  }

  /** Readable text for an ArkTS error (JSON.stringify of an Error is "{}"). */
  private errText(e: Object): string {
    try {
      const err = e as Error
      if (err !== undefined && err !== null && typeof err.message === 'string') {
        return err.message
      }
      return JSON.stringify(e)
    } catch (inner) {
      return 'unknown error'
    }
  }

  /**
   * Poll tunState() for up to ~2 s: the REST controller may take a moment to
   * bind after hub.Parse returns, and a false negative here tears down a tun
   * that is actually working.
   */
  private async waitTun(): Promise<string> {
    let verdict = this.tunState()
    for (let i = 0; i < 10 && verdict.length > 0; i++) {
      await new Promise<void>((resolve: () => void) => {
        setTimeout(() => resolve(), 200)
      })
      verdict = this.tunState()
    }
    return verdict
  }

  /**
   * Empty string when the local core reports tun.enable = true, otherwise a
   * description of what the tun check saw (used for the failure status).
   */
  private tunState(): string {
    try {
      const raw = bridge.coreRestGet('/configs')
      if (raw.length === 0) {
        return `configs REST empty (${bridge.lastError()})`
      }
      const cfg = JSON.parse(raw) as Record<string, Object>
      const tun = cfg['tun'] as Record<string, Object>
      if (tun === undefined || tun === null) {
        return 'configs has no tun section'
      }
      hilog.info(0x0666, TAG, 'vpn tun state enable=%{public}s fd=%{public}s',
        String(tun['enable']), String(tun['file-descriptor']))
      if (tun['enable'] === true) return ''
      return `enable=${String(tun['enable'])} fd=${String(tun['file-descriptor'])}`
    } catch (e) {
      return `tun check threw: ${this.errText(e)}`
    }
  }

  async onDestroy(): Promise<void> {
    this.supervisorToken += 1
    const errors: string[] = []
    try {
      bridge.coreStopEmbedded()
    } catch (e) {
      errors.push(`coreStop: ${JSON.stringify(e)}`)
    }
    try {
      await this.vpnConnection?.destroy()
    } catch (e) {
      errors.push(`destroy: ${JSON.stringify(e)}`)
    }
    this.vpnConnection = null
    this.writeStatus(errors.length > 0 ? `failed:${errors.join(' | ')}` : 'stopped')
  }
}
