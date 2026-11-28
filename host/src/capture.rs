//! DXGI Desktop Duplication capture of a single monitor.
//! Keeps the last frame in a CPU-readable staging texture so we can re-encode it
//! (e.g. after the iPad rotates) even when the desktop is idle.
use windows::core::Interface;
use windows::Win32::Foundation::HMODULE;
use windows::Win32::Graphics::Direct3D::D3D_DRIVER_TYPE_UNKNOWN;
use windows::Win32::Graphics::Direct3D11::*;
use windows::Win32::Graphics::Dxgi::Common::DXGI_SAMPLE_DESC;
use windows::Win32::Graphics::Dxgi::*;

pub struct MonitorInfo {
    pub index: usize,
    pub name: String,
    pub rect: (i32, i32, i32, i32),
    pub primary: bool,
    pub attached: bool,
}

/// All outputs in DXGI enumeration order (the index is what `--monitor N` means).
pub fn list_monitors() -> Vec<MonitorInfo> {
    let mut v = Vec::new();
    unsafe {
        let Ok(factory) = CreateDXGIFactory1::<IDXGIFactory1>() else { return v };
        let mut ai = 0u32;
        while let Ok(adapter) = factory.EnumAdapters1(ai) {
            let mut oi = 0u32;
            while let Ok(output) = adapter.EnumOutputs(oi) {
                if let Ok(d) = output.GetDesc() {
                    let r = d.DesktopCoordinates;
                    let len = d.DeviceName.iter().position(|&c| c == 0).unwrap_or(d.DeviceName.len());
                    v.push(MonitorInfo {
                        index: v.len(),
                        name: String::from_utf16_lossy(&d.DeviceName[..len]),
                        rect: (r.left, r.top, r.right, r.bottom),
                        primary: r.left == 0 && r.top == 0,
                        attached: d.AttachedToDesktop.as_bool(),
                    });
                }
                oi += 1;
            }
            ai += 1;
        }
    }
    v
}

/// "auto" = the last attached, non-primary monitor (normally the virtual display you added); or a number.
pub fn resolve_monitor(spec: &str) -> Result<usize, String> {
    if let Ok(n) = spec.parse::<usize>() {
        return Ok(n);
    }
    list_monitors()
        .iter()
        .rev()
        .find(|m| m.attached && !m.primary)
        .map(|m| m.index)
        .ok_or_else(|| "no extra monitor found. Add a virtual display first (see README), or use --monitor 0 to mirror the main screen".to_string())
}

pub struct Capturer {
    ctx: ID3D11DeviceContext,
    device: ID3D11Device,
    dupl: IDXGIOutputDuplication,
    staging: Option<ID3D11Texture2D>,
    /// Desktop coordinates of this monitor: left, top, right, bottom.
    pub rect: (i32, i32, i32, i32),
    pub w: u32,
    pub h: u32,
}

pub enum Acquire {
    /// Desktop pixels changed and were copied.
    New,
    /// Nothing new (timeout or pointer-only update).
    Idle,
    /// Duplication lost (mode change, UAC, lock screen...) - recreate the capturer.
    Lost,
}

impl Capturer {
    pub fn new(monitor: usize) -> Result<Capturer, String> {
        unsafe {
            let factory: IDXGIFactory1 = CreateDXGIFactory1().map_err(|e| format!("CreateDXGIFactory1: {e}"))?;
            let mut n = 0usize;
            let mut ai = 0u32;
            while let Ok(adapter) = factory.EnumAdapters1(ai) {
                let mut oi = 0u32;
                while let Ok(output) = adapter.EnumOutputs(oi) {
                    if n == monitor {
                        return Self::from_output(&adapter, &output);
                    }
                    n += 1;
                    oi += 1;
                }
                ai += 1;
            }
            Err(format!("monitor {monitor} not found ({n} monitors detected)"))
        }
    }

    unsafe fn from_output(adapter: &IDXGIAdapter1, output: &IDXGIOutput) -> Result<Capturer, String> {
        let desc = output.GetDesc().map_err(|e| format!("GetDesc: {e}"))?;
        let r = desc.DesktopCoordinates;
        let base: IDXGIAdapter = adapter.cast().map_err(|e| format!("cast adapter: {e}"))?;
        let mut device: Option<ID3D11Device> = None;
        let mut ctx: Option<ID3D11DeviceContext> = None;
        D3D11CreateDevice(
            &base,
            D3D_DRIVER_TYPE_UNKNOWN,
            HMODULE::default(),
            D3D11_CREATE_DEVICE_FLAG(0),
            None,
            D3D11_SDK_VERSION,
            Some(&mut device),
            None,
            Some(&mut ctx),
        )
        .map_err(|e| format!("D3D11CreateDevice: {e}"))?;
        let device = device.ok_or("no D3D11 device")?;
        let ctx = ctx.ok_or("no D3D11 context")?;
        let output1: IDXGIOutput1 = output.cast().map_err(|e| format!("IDXGIOutput1: {e}"))?;
        let dupl = output1
            .DuplicateOutput(&device)
            .map_err(|e| format!("DuplicateOutput failed ({e}). Is another app duplicating this screen, or is this a remote session?"))?;
        Ok(Capturer {
            ctx,
            device,
            dupl,
            staging: None,
            rect: (r.left, r.top, r.right, r.bottom),
            w: (r.right - r.left) as u32,
            h: (r.bottom - r.top) as u32,
        })
    }

    pub fn has_frame(&self) -> bool {
        self.staging.is_some()
    }

    pub fn acquire(&mut self, timeout_ms: u32) -> Acquire {
        unsafe {
            let mut info = DXGI_OUTDUPL_FRAME_INFO::default();
            let mut res: Option<IDXGIResource> = None;
            match self.dupl.AcquireNextFrame(timeout_ms, &mut info, &mut res) {
                Ok(()) => {}
                Err(e) if e.code() == DXGI_ERROR_WAIT_TIMEOUT => return Acquire::Idle,
                Err(_) => return Acquire::Lost,
            }
            let mut changed = false;
            // LastPresentTime == 0 means only the mouse pointer moved.
            if info.LastPresentTime != 0 {
                if let Some(res) = res {
                    if let Ok(tex) = res.cast::<ID3D11Texture2D>() {
                        let mut d = D3D11_TEXTURE2D_DESC::default();
                        tex.GetDesc(&mut d);
                        if self.staging.is_none() || self.w != d.Width || self.h != d.Height {
                            let sd = D3D11_TEXTURE2D_DESC {
                                Width: d.Width,
                                Height: d.Height,
                                MipLevels: 1,
                                ArraySize: 1,
                                Format: d.Format,
                                SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 },
                                Usage: D3D11_USAGE_STAGING,
                                BindFlags: 0,
                                CPUAccessFlags: D3D11_CPU_ACCESS_READ.0 as u32,
                                MiscFlags: 0,
                            };
                            let mut st: Option<ID3D11Texture2D> = None;
                            if self.device.CreateTexture2D(&sd, None, Some(&mut st)).is_ok() {
                                self.staging = st;
                                self.w = d.Width;
                                self.h = d.Height;
                            }
                        }
                        if let Some(st) = &self.staging {
                            self.ctx.CopyResource(st, &tex);
                            changed = true;
                        }
                    }
                }
            }
            let _ = self.dupl.ReleaseFrame();
            if changed {
                Acquire::New
            } else {
                Acquire::Idle
            }
        }
    }

    /// Map the staging texture and hand the BGRA pixels (and row pitch) to `f`.
    pub fn with_pixels<R>(&self, f: impl FnOnce(&[u8], usize) -> R) -> Option<R> {
        let st = self.staging.as_ref()?;
        unsafe {
            let mut m = D3D11_MAPPED_SUBRESOURCE::default();
            self.ctx.Map(st, 0, D3D11_MAP_READ, 0, Some(&mut m)).ok()?;
            let pitch = m.RowPitch as usize;
            let slice = std::slice::from_raw_parts(m.pData as *const u8, pitch * self.h as usize);
            let r = f(slice, pitch);
            self.ctx.Unmap(st, 0);
            Some(r)
        }
    }
}
