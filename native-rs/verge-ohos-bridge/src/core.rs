//! mihomo sidecar management, mirroring Verge's core-manager process model:
//! spawn the bundled executable with `-d <data_dir> -f <config>`, health-check
//! the external-controller REST API, stop on demand.

use serde_yaml::Mapping;
use std::io::Read;
use std::process::{Child, Command, Stdio};
use std::sync::Mutex;
use std::time::{Duration, Instant};

pub struct CoreHandle {
    child: Child,
    controller: String,
    secret: String,
}

static CORE: Mutex<Option<CoreHandle>> = Mutex::new(None);

pub struct CoreStart<'a> {
    pub binary_path: &'a str,
    pub data_dir: &'a str,
    pub runtime_config_path: &'a str,
}

/// Last runtime config written/generated, so `rest_get` can reach a core
/// spawned in a *different* process (e.g. the VPN extension) via its
/// external-controller address without a local CoreHandle.
static RUNTIME_CONFIG_PATH: Mutex<Option<String>> = Mutex::new(None);

pub fn remember_runtime_config(path: &str) {
    if let Ok(mut g) = RUNTIME_CONFIG_PATH.lock() {
        *g = Some(path.to_owned());
    }
}

fn rest_by_runtime_config(path: &str) -> Result<String, String> {
    let cfg_path = {
        let g = RUNTIME_CONFIG_PATH.lock().map_err(|e| e.to_string())?;
        g.clone().ok_or("core not started")?
    };
    let yaml = std::fs::read_to_string(&cfg_path)
        .map_err(|e| format!("read runtime config: {e}"))?;
    let map: Mapping = serde_yaml::from_str(&yaml)
        .map_err(|e| format!("parse runtime config: {e}"))?;
    let controller = super::config::external_controller(&map)
        .ok_or("runtime config has no external-controller")?;
    let secret = super::config::secret(&map).unwrap_or_default();
    get_json(&format!("http://{controller}"), &secret, path)
}

/// Spawn mihomo as a sidecar. Fails if one is already running.
pub fn start(spec: CoreStart) -> Result<u32, String> {
    let mut guard = CORE.lock().map_err(|e| e.to_string())?;
    if guard.is_some() {
        return Err("core already running".into());
    }

    remember_runtime_config(spec.runtime_config_path);
    let yaml = std::fs::read_to_string(spec.runtime_config_path)
        .map_err(|e| format!("read runtime config: {e}"))?;
    let map: Mapping = serde_yaml::from_str(&yaml)
        .map_err(|e| format!("parse runtime config: {e}"))?;
    let controller = super::config::external_controller(&map)
        .ok_or("runtime config has no external-controller")?;
    let secret = super::config::secret(&map).unwrap_or_default();

    std::fs::create_dir_all(spec.data_dir).map_err(|e| format!("create data dir: {e}"))?;
    let child = Command::new(spec.binary_path)
        .arg("-d")
        .arg(spec.data_dir)
        .arg("-f")
        .arg(spec.runtime_config_path)
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|e| format!("spawn {}: {e}", spec.binary_path))?;
    let pid = child.id();

    *guard = Some(CoreHandle {
        child,
        controller: format!("http://{controller}"),
        secret,
    });
    Ok(pid)
}

/// Kill the running core and reap it. Returns stopped pid.
pub fn stop() -> Result<Option<u32>, String> {
    let mut guard = CORE.lock().map_err(|e| e.to_string())?;
    match guard.take() {
        Some(mut h) => {
            let pid = h.child.id();
            let _ = h.child.kill();
            let _ = h.child.wait();
            Ok(Some(pid))
        }
        None => Ok(None),
    }
}

/// 0 = not running, 1 = running (and process alive).
pub fn status() -> Result<i32, String> {
    let mut guard = CORE.lock().map_err(|e| e.to_string())?;
    match guard.as_mut() {
        None => Ok(0),
        Some(h) => match h.child.try_wait() {
            Ok(Some(_)) => {
                *guard = None;
                Ok(0)
            }
            Ok(None) => Ok(1),
            Err(e) => Err(e.to_string()),
        },
    }
}

fn get_json(base: &str, secret: &str, path: &str) -> Result<String, String> {
    let resp = ureq::get(&format!("{base}{path}"))
        // Delay probes (`/proxies/{name}/delay`) keep the connection open
        // until the upstream answers or the node times out, so this must be
        // generous — 2 s produced false "Timeout" results on slow nodes.
        .timeout(Duration::from_secs(10))
        .set("Authorization", &format!("Bearer {secret}"))
        .call()
        .map_err(|e| e.to_string())?;
    let mut body = String::new();
    let mut owned = resp.into_reader();
    let reader: &mut dyn std::io::Read = &mut owned;
    reader
        .take(1 << 20)
        .read_to_string(&mut body)
        .map_err(|e| e.to_string())?;
    Ok(body)
}

/// Poll `{external-controller}/version` until mihomo answers, up to `timeout_ms`.
pub fn wait_ready(timeout_ms: u64) -> Result<String, String> {
    let deadline = Instant::now() + Duration::from_millis(timeout_ms);
    loop {
        {
            let guard = CORE.lock().map_err(|e| e.to_string())?;
            match guard.as_ref() {
                None => return Err("core not started".into()),
                Some(h) => {
                    if let Ok(body) = get_json(&h.controller, &h.secret, "/version") {
                        return Ok(body);
                    }
                }
            }
        }
        if Instant::now() > deadline {
            return Err("core did not become ready in time".into());
        }
        std::thread::sleep(Duration::from_millis(250));
    }
}

/// GET an arbitrary core REST path with auth (e.g. `/proxies`, `/configs`).
/// Falls back to the external-controller address from the last runtime config
/// when no core was spawned in *this* process (VPN extension owns the core).
pub fn rest_get(path: &str) -> Result<String, String> {
    {
        let guard = CORE.lock().map_err(|e| e.to_string())?;
        if let Some(h) = guard.as_ref() {
            return get_json(&h.controller, &h.secret, path);
        }
    }
    rest_by_runtime_config(path)
}

fn rest_apply(
    method: &str,
    path: &str,
    body: &str,
) -> Result<String, String> {
    let (controller, secret) = {
        let guard = CORE.lock().map_err(|e| e.to_string())?;
        match guard.as_ref() {
            Some(h) => (h.controller.clone(), h.secret.clone()),
            None => {
                let cfg_path = {
                    let g = RUNTIME_CONFIG_PATH.lock().map_err(|e| e.to_string())?;
                    g.clone().ok_or("core not started")?
                };
                let yaml = std::fs::read_to_string(&cfg_path)
                    .map_err(|e| format!("read runtime config: {e}"))?;
                let map: Mapping = serde_yaml::from_str(&yaml)
                    .map_err(|e| format!("parse runtime config: {e}"))?;
                let controller = super::config::external_controller(&map)
                    .ok_or("runtime config has no external-controller")?;
                let secret = super::config::secret(&map).unwrap_or_default();
                (format!("http://{controller}"), secret)
            }
        }
    };
    let agent = ureq::AgentBuilder::new()
        .timeout(Duration::from_secs(10))
        .build();
    let req = match method {
        "PUT" => agent.put(&format!("{controller}{path}")),
        "POST" => agent.post(&format!("{controller}{path}")),
        "PATCH" => agent.patch(&format!("{controller}{path}")),
        other => return Err(format!("unsupported method {other}")),
    };
    let resp = req
        .set("Authorization", &format!("Bearer {secret}"))
        .set("Content-Type", "application/json")
        .send_string(body)
        .map_err(|e| e.to_string())?;
    let mut out = String::new();
    resp.into_reader()
        .take(1 << 20)
        .read_to_string(&mut out)
        .map_err(|e| e.to_string())?;
    Ok(out)
}

/// Mutating REST call (e.g. PUT /proxies/{group} to select a node).
pub fn rest_apply_json(method: &str, path: &str, body: &str) -> Result<String, String> {
    rest_apply(method, path, body)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rest_errors_when_not_started() {
        let _ = stop();
        assert!(rest_get("/version").is_err());
        assert!(wait_ready(1).is_err());
    }
}
