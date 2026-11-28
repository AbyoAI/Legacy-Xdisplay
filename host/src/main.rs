//! xdisplay-host: use an old iPad as a USB extra screen (Windows).
#[cfg(not(windows))]
fn main() {
    eprintln!("xdisplay-host only runs on Windows (DXGI capture).");
}

#[cfg(windows)]
mod capture;
#[cfg(windows)]
mod input;
#[cfg(windows)]
mod media;

#[cfg(windows)]
fn main() {
    win::run();
}

#[cfg(windows)]
mod win {
    use crate::{capture::*, input, media};
    use jpeg_encoder::{ColorType, Encoder};
    use std::io;
    use std::net::{Shutdown, TcpStream};
    use std::sync::atomic::{AtomicBool, AtomicI32, AtomicU32, Ordering::Relaxed};
    use std::sync::{Arc, Mutex};
    use std::thread::sleep;
    use std::time::{Duration, Instant};
    use xdlite::{proto, scale, usbmux};

    struct Opts {
        monitor: String,
        port: u16,
        fps: u32,
        quality: u32,
        tcp: Option<String>,
        list: bool,
        list_monitors: bool,
    }

    const USAGE: &str = "usage: xdisplay-host [--monitor auto|N] [--port 7788] [--fps 30] [--quality 70]\n\
                         \x20                    [--tcp host:port] [--list] [--list-monitors]\n\
                         fps/quality are only starting values; the iPad app overrides them.";

    fn parse_args() -> Opts {
        let mut o = Opts { monitor: "auto".into(), port: 7788, fps: 30, quality: 70, tcp: None, list: false, list_monitors: false };
        let mut a = std::env::args().skip(1);
        while let Some(k) = a.next() {
            let mut val = || a.next().unwrap_or_default();
            match k.as_str() {
                "--monitor" => o.monitor = val(),
                "--port" => o.port = val().parse().unwrap_or(7788),
                "--fps" => o.fps = val().parse().unwrap_or(30),
                "--quality" => o.quality = val().parse().unwrap_or(70),
                "--tcp" => o.tcp = Some(val()),
                "--list" => o.list = true,
                "--list-monitors" => o.list_monitors = true,
                _ => {
                    eprintln!("{USAGE}");
                    std::process::exit(2);
                }
            }
        }
        o
    }

    /// Settings shared between the network reader and the capture loop.
    struct Shared {
        tw: AtomicU32,
        th: AtomicU32,
        quality: AtomicU32,
        fps: AtomicU32, // 0 = paused (iPad screen blanked)
        scale: AtomicU32,
        dirty: AtomicBool,
        alive: AtomicBool,
        rl: AtomicI32,
        rt: AtomicI32,
        rr: AtomicI32,
        rb: AtomicI32,
    }

    /// Serialises writes from the video loop and the media poller onto one socket.
    struct Out(Mutex<TcpStream>);
    impl Out {
        fn send(&self, ty: u8, payload: &[u8]) -> io::Result<()> {
            let mut g = self.0.lock().unwrap();
            proto::write_msg(&mut *g, ty, payload)
        }
    }

    pub fn run() {
        input::init();
        let o = parse_args();
        if o.list_monitors {
            let m = list_monitors();
            if m.is_empty() {
                println!("no monitors found");
            }
            for m in m {
                println!(
                    "{}: {} {}x{} at ({},{}){}{}",
                    m.index,
                    m.name,
                    m.rect.2 - m.rect.0,
                    m.rect.3 - m.rect.1,
                    m.rect.0,
                    m.rect.1,
                    if m.primary { "  [primary]" } else { "" },
                    if m.attached { "" } else { "  [not attached to desktop]" }
                );
            }
            return;
        }
        if o.list {
            match usbmux::list_devices() {
                Ok(d) if d.is_empty() => println!("no iOS devices (is the iPad plugged in and trusted?)"),
                Ok(d) => d.iter().for_each(|d| println!("id={} serial={} usb={}", d.id, d.serial, d.usb)),
                Err(e) => println!("cannot reach Apple Mobile Device Service: {e} (install iTunes or Apple Devices)"),
            }
            return;
        }
        let monitor = match resolve_monitor(&o.monitor) {
            Ok(m) => m,
            Err(e) => {
                println!("error: {e}");
                return;
            }
        };
        if let Some(m) = list_monitors().into_iter().find(|m| m.index == monitor) {
            println!("capturing monitor {}: {} {}x{}{}", m.index, m.name, m.rect.2 - m.rect.0, m.rect.3 - m.rect.1,
                if m.primary { " (this is your PRIMARY screen - mirror mode)" } else { "" });
        }
        let shared = Arc::new(Shared {
            tw: AtomicU32::new(1024),
            th: AtomicU32::new(768),
            quality: AtomicU32::new(o.quality.clamp(10, 95)),
            fps: AtomicU32::new(o.fps.clamp(5, 60)),
            scale: AtomicU32::new(100),
            dirty: AtomicBool::new(true),
            alive: AtomicBool::new(true),
            rl: AtomicI32::new(0),
            rt: AtomicI32::new(0),
            rr: AtomicI32::new(1),
            rb: AtomicI32::new(1),
        });
        println!("waiting for the iPad app (port {})...", o.port);
        let mut last_msg = String::new();
        loop {
            match connect(&o) {
                Ok(s) => {
                    println!("connected");
                    last_msg.clear();
                    shared.alive.store(true, Relaxed);
                    shared.dirty.store(true, Relaxed);
                    if let Err(e) = session(s, &shared, monitor) {
                        println!("session ended: {e}");
                    }
                    println!("waiting for the iPad app...");
                }
                Err(e) => {
                    let m = e.to_string();
                    if m != last_msg {
                        println!("  {m}");
                        last_msg = m;
                    }
                    sleep(Duration::from_millis(1000));
                }
            }
        }
    }

    fn connect(o: &Opts) -> io::Result<TcpStream> {
        if let Some(addr) = &o.tcp {
            let s = TcpStream::connect(addr)?;
            s.set_nodelay(true).ok();
            return Ok(s);
        }
        let devs = usbmux::list_devices()?;
        let d = devs
            .iter()
            .find(|d| d.usb)
            .or(devs.first())
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotFound, "no iPad connected via USB"))?;
        let s = usbmux::connect(d.id, o.port)?;
        s.set_nodelay(true).ok();
        Ok(s)
    }

    fn reader(mut s: TcpStream, sh: Arc<Shared>) {
        while let Ok((ty, p)) = proto::read_msg(&mut s) {
            match ty {
                proto::T_HELLO => {
                    if let Some(h) = proto::Hello::parse(&p) {
                        sh.tw.store(h.width as u32, Relaxed);
                        sh.th.store(h.height as u32, Relaxed);
                        sh.dirty.store(true, Relaxed);
                    }
                }
                proto::T_TOUCH => {
                    if let Some(t) = proto::Touch::parse(&p) {
                        let r = (sh.rl.load(Relaxed), sh.rt.load(Relaxed), sh.rr.load(Relaxed), sh.rb.load(Relaxed));
                        input::touch(t.action, t.x, t.y, r);
                    }
                }
                proto::T_CONFIG => {
                    if let Some(c) = proto::Config::parse(&p) {
                        sh.quality.store(c.quality as u32, Relaxed);
                        sh.fps.store(c.fps as u32, Relaxed);
                        sh.scale.store(c.scale as u32, Relaxed);
                        sh.dirty.store(true, Relaxed);
                    }
                }
                proto::T_MOUSE => {
                    if let Some(m) = proto::Mouse::parse(&p) {
                        input::mouse(m.kind, m.a, m.b);
                    }
                }
                proto::T_KEY => {
                    if let Some(k) = proto::Key::parse(&p) {
                        input::key(k.action, k.vk, k.flags);
                    }
                }
                proto::T_TEXT => {
                    if let Ok(t) = std::str::from_utf8(&p) {
                        input::text(t);
                    }
                }
                _ => {}
            }
        }
        sh.alive.store(false, Relaxed);
    }

    /// Sends "now playing" updates every 2 s (only when something changed).
    fn media_loop(out: Arc<Out>, sh: Arc<Shared>) {
        media::init();
        let mut last: Option<(u8, String)> = None;
        while sh.alive.load(Relaxed) {
            let cur = media::now_playing();
            if cur != last {
                let (st, text) = cur.clone().unwrap_or((0, String::new()));
                let mut p = vec![st];
                p.extend_from_slice(text.as_bytes());
                if out.send(proto::T_MEDIA, &p).is_err() {
                    return;
                }
                last = cur;
            }
            for _ in 0..20 {
                if !sh.alive.load(Relaxed) {
                    return;
                }
                sleep(Duration::from_millis(100));
            }
        }
    }

    fn session(stream: TcpStream, sh: &Arc<Shared>, monitor: usize) -> Result<(), String> {
        let rs = stream.try_clone().map_err(|e| e.to_string())?;
        let sh2 = sh.clone();
        std::thread::spawn(move || reader(rs, sh2));
        let out = Arc::new(Out(Mutex::new(stream.try_clone().map_err(|e| e.to_string())?)));
        {
            let (o2, s2) = (out.clone(), sh.clone());
            std::thread::spawn(move || media_loop(o2, s2));
        }

        let mut cap = new_capturer(monitor, sh)?;
        let (mut scaled, mut jpeg) = (Vec::<u8>::new(), Vec::<u8>::with_capacity(512 * 1024));
        let mut last = Instant::now() - Duration::from_secs(1);
        let result = loop {
            if !sh.alive.load(Relaxed) {
                break Ok(());
            }
            let fps = sh.fps.load(Relaxed);
            if fps == 0 {
                sleep(Duration::from_millis(100)); // iPad screen is blanked: do no work at all
                continue;
            }
            let interval = Duration::from_millis(1000 / fps as u64);
            let since = last.elapsed();
            if since < interval {
                sleep(interval - since);
            }
            let new = match cap.acquire(interval.as_millis() as u32) {
                Acquire::New => true,
                Acquire::Idle => false,
                Acquire::Lost => {
                    sleep(Duration::from_millis(300));
                    if let Ok(c) = new_capturer(monitor, sh) {
                        cap = c;
                        sh.dirty.store(true, Relaxed);
                    }
                    continue; // e.g. UAC / lock screen: keep retrying
                }
            };
            let force = sh.dirty.swap(false, Relaxed);
            if !(new || force) {
                continue;
            }
            if !cap.has_frame() {
                sh.dirty.store(true, Relaxed);
                continue;
            }
            let pct = sh.scale.load(Relaxed).clamp(25, 100);
            let tw = sh.tw.load(Relaxed) * pct / 100;
            let th = sh.th.load(Relaxed) * pct / 100;
            let (sw, shh) = (cap.w, cap.h);
            let (dw, dh) = scale::fit(sw, shh, tw, th);
            cap.with_pixels(|px, pitch| {
                scale::scale_bgra(px, sw as usize, shh as usize, pitch, &mut scaled, dw as usize, dh as usize)
            });
            jpeg.clear();
            let enc = Encoder::new(&mut jpeg, sh.quality.load(Relaxed) as u8);
            if let Err(e) = enc.encode(&scaled, dw as u16, dh as u16, ColorType::Bgra) {
                break Err(format!("jpeg: {e}"));
            }
            if let Err(e) = out.send(proto::T_FRAME, &jpeg) {
                break Err(format!("send: {e}"));
            }
            last = Instant::now();
        };
        sh.alive.store(false, Relaxed);
        let _ = stream_shutdown(&out);
        result
    }

    fn stream_shutdown(out: &Out) -> io::Result<()> {
        out.0.lock().unwrap().shutdown(Shutdown::Both)
    }

    fn new_capturer(monitor: usize, sh: &Shared) -> Result<Capturer, String> {
        let c = Capturer::new(monitor)?;
        sh.rl.store(c.rect.0, Relaxed);
        sh.rt.store(c.rect.1, Relaxed);
        sh.rr.store(c.rect.2, Relaxed);
        sh.rb.store(c.rect.3, Relaxed);
        Ok(c)
    }
}
