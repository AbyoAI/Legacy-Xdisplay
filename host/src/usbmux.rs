//! Minimal usbmuxd client (plist protocol, version 1).
//! On Windows, Apple Mobile Device Service (installed with iTunes / Apple Devices)
//! listens on 127.0.0.1:27015.
use std::io::{self, Read, Write};
use std::net::{TcpStream, ToSocketAddrs};
use std::time::Duration;

pub const USBMUXD_ADDR: &str = "127.0.0.1:27015";

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Device {
    pub id: u32,
    pub serial: String,
    pub usb: bool,
}

fn request_xml(msg_type: &str, extra: &str) -> String {
    format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n\
<plist version=\"1.0\">\n<dict>\n\
<key>BundleID</key><string>com.xdlite.host</string>\n\
<key>ClientVersionString</key><string>xdlite-1</string>\n\
<key>MessageType</key><string>{msg_type}</string>\n\
<key>ProgName</key><string>xdlite</string>\n\
<key>kLibUSBMuxVersion</key><integer>3</integer>\n\
{extra}</dict>\n</plist>\n"
    )
}

fn send_plist(s: &mut TcpStream, xml: &str, tag: u32) -> io::Result<()> {
    let total = 16 + xml.len() as u32;
    let mut buf = Vec::with_capacity(total as usize);
    buf.extend_from_slice(&total.to_le_bytes());
    buf.extend_from_slice(&1u32.to_le_bytes()); // protocol version 1 (plist)
    buf.extend_from_slice(&8u32.to_le_bytes()); // message type 8 = plist
    buf.extend_from_slice(&tag.to_le_bytes());
    buf.extend_from_slice(xml.as_bytes());
    s.write_all(&buf)
}

fn read_plist(s: &mut TcpStream) -> io::Result<String> {
    let mut h = [0u8; 16];
    s.read_exact(&mut h)?;
    let len = u32::from_le_bytes([h[0], h[1], h[2], h[3]]) as usize;
    if !(16..=4 * 1024 * 1024).contains(&len) {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "bad usbmuxd length"));
    }
    let mut body = vec![0u8; len - 16];
    s.read_exact(&mut body)?;
    Ok(String::from_utf8_lossy(&body).into_owned())
}

/// Every `<integer>` that directly follows `<key>KEY</key>`.
fn ints_after(xml: &str, key: &str) -> Vec<i64> {
    values_after(xml, key, "<integer>", "</integer>").iter().filter_map(|v| v.trim().parse().ok()).collect()
}
fn strings_after(xml: &str, key: &str) -> Vec<String> {
    values_after(xml, key, "<string>", "</string>")
}
fn values_after(xml: &str, key: &str, open: &str, close: &str) -> Vec<String> {
    let needle = format!("<key>{key}</key>");
    let mut out = Vec::new();
    let mut rest = xml;
    while let Some(i) = rest.find(&needle) {
        rest = &rest[i + needle.len()..];
        let trimmed = rest.trim_start();
        if let Some(t) = trimmed.strip_prefix(open) {
            if let Some(e) = t.find(close) {
                out.push(t[..e].to_string());
            }
        }
    }
    out
}

fn open(addr: impl ToSocketAddrs) -> io::Result<TcpStream> {
    let s = TcpStream::connect(addr)?;
    s.set_nodelay(true).ok();
    s.set_read_timeout(Some(Duration::from_secs(5))).ok();
    Ok(s)
}

pub fn list_devices() -> io::Result<Vec<Device>> {
    list_devices_at(USBMUXD_ADDR)
}

pub fn list_devices_at(addr: impl ToSocketAddrs) -> io::Result<Vec<Device>> {
    let mut s = open(addr)?;
    send_plist(&mut s, &request_xml("ListDevices", ""), 1)?;
    let xml = read_plist(&mut s)?;
    let mut ids: Vec<i64> = Vec::new();
    for id in ints_after(&xml, "DeviceID") {
        if !ids.contains(&id) {
            ids.push(id);
        }
    }
    let serials = strings_after(&xml, "SerialNumber");
    let ctypes = strings_after(&xml, "ConnectionType");
    Ok(ids
        .iter()
        .enumerate()
        .map(|(i, id)| Device {
            id: *id as u32,
            serial: serials.get(i).cloned().unwrap_or_else(|| "?".into()),
            usb: ctypes.len() != ids.len() || ctypes[i] == "USB",
        })
        .collect())
}

pub fn connect(device_id: u32, port: u16) -> io::Result<TcpStream> {
    connect_at(USBMUXD_ADDR, device_id, port)
}

/// Ask usbmuxd for a tunnel to `port` on the device. On success the returned socket is
/// a plain byte stream to the app listening on that port.
pub fn connect_at(addr: impl ToSocketAddrs, device_id: u32, port: u16) -> io::Result<TcpStream> {
    let mut s = open(addr)?;
    // usbmuxd wants the port in network byte order, packed in an integer.
    let port_be = port.swap_bytes() as u32;
    let extra = format!("<key>DeviceID</key><integer>{device_id}</integer>\n<key>PortNumber</key><integer>{port_be}</integer>\n");
    send_plist(&mut s, &request_xml("Connect", &extra), 2)?;
    let xml = read_plist(&mut s)?;
    match ints_after(&xml, "Number").first().copied() {
        Some(0) => {
            s.set_read_timeout(None).ok();
            Ok(s)
        }
        Some(3) => Err(io::Error::new(io::ErrorKind::ConnectionRefused, "app not listening on iPad (open the app first)")),
        Some(2) => Err(io::Error::new(io::ErrorKind::NotConnected, "device not connected")),
        Some(n) => Err(io::Error::new(io::ErrorKind::Other, format!("usbmuxd error {n}"))),
        None => Err(io::Error::new(io::ErrorKind::InvalidData, "unexpected usbmuxd reply")),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::TcpListener;
    use std::thread;

    fn serve_once(reply: &'static str) -> (std::net::SocketAddr, thread::JoinHandle<String>) {
        let l = TcpListener::bind("127.0.0.1:0").unwrap();
        let addr = l.local_addr().unwrap();
        let h = thread::spawn(move || {
            let (mut c, _) = l.accept().unwrap();
            let req = read_plist(&mut c).unwrap();
            let total = 16 + reply.len() as u32;
            let mut b = Vec::new();
            for v in [total, 1, 8, 1] {
                b.extend_from_slice(&v.to_le_bytes());
            }
            b.extend_from_slice(reply.as_bytes());
            c.write_all(&b).unwrap();
            req
        });
        (addr, h)
    }

    const LIST_REPLY: &str = "<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>DeviceList</key><array>\
<dict><key>DeviceID</key><integer>4</integer><key>MessageType</key><string>Attached</string><key>Properties</key><dict>\
<key>ConnectionType</key><string>USB</string><key>DeviceID</key><integer>4</integer>\
<key>SerialNumber</key><string>ABC123</string></dict></dict></array></dict></plist>";

    #[test]
    fn lists_devices() {
        let (addr, h) = serve_once(LIST_REPLY);
        let d = list_devices_at(addr).unwrap();
        assert_eq!(d, vec![Device { id: 4, serial: "ABC123".into(), usb: true }]);
        assert!(h.join().unwrap().contains("<string>ListDevices</string>"));
    }

    #[test]
    fn connect_sends_swapped_port_and_accepts_ok() {
        let (addr, h) = serve_once("<plist><dict><key>MessageType</key><string>Result</string><key>Number</key><integer>0</integer></dict></plist>");
        connect_at(addr, 4, 7788).unwrap();
        let req = h.join().unwrap();
        assert!(req.contains("<key>DeviceID</key><integer>4</integer>"));
        assert!(req.contains(&format!("<integer>{}</integer>", 7788u16.swap_bytes()))); // 27678
    }

    #[test]
    fn connect_refused_maps_to_friendly_error() {
        let (addr, _h) = serve_once("<plist><dict><key>Number</key><integer>3</integer></dict></plist>");
        let e = connect_at(addr, 1, 7788).unwrap_err();
        assert_eq!(e.kind(), io::ErrorKind::ConnectionRefused);
    }
}
