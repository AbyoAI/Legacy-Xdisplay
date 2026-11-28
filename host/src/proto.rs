//! Wire protocol between the Windows host and the iPad app.
//!
//! Every message: `u32 length (big-endian, counts type+payload)` `u8 type` `payload`.
//!
//! iPad -> PC
//!   HELLO  (1): u8 version, u16 width, u16 height   (drawable size in pixels)
//!   TOUCH  (3): u8 action (0 down, 1 move, 2 up), u16 x, u16 y  (0..65535 across the frame)
//!   CONFIG (4): u8 jpeg quality (10..95), u8 fps (0 = paused, else 5..60), u8 scale percent (25..100)
//!   MOUSE  (5): u8 kind, i16 a, i16 b   kind 0 = relative move (dx,dy); 1 = button down (a: 0 L,1 R,2 M);
//!                                       2 = button up; 3 = wheel (a = vertical, b = horizontal, 120 = one notch)
//!   KEY    (6): u8 action (0 down, 1 up), u16 Windows virtual-key code, u8 flags (bit0 = extended key)
//!   TEXT   (7): UTF-8 text to type (any language)
//! PC -> iPad
//!   FRAME  (2): a complete baseline JPEG image
//!   MEDIA  (8): u8 status (0 none, 1 playing, 2 paused/stopped), UTF-8 "title\nartist"
use std::io::{self, Read, Write};

pub const VERSION: u8 = 1;
pub const T_HELLO: u8 = 1;
pub const T_FRAME: u8 = 2;
pub const T_TOUCH: u8 = 3;
pub const T_CONFIG: u8 = 4;
pub const T_MOUSE: u8 = 5;
pub const T_KEY: u8 = 6;
pub const T_TEXT: u8 = 7;
pub const T_MEDIA: u8 = 8;
pub const MAX_MSG: usize = 16 * 1024 * 1024;

pub fn write_msg<W: Write>(w: &mut W, ty: u8, payload: &[u8]) -> io::Result<()> {
    let len = (payload.len() + 1) as u32;
    let mut buf = Vec::with_capacity(5 + payload.len());
    buf.extend_from_slice(&len.to_be_bytes());
    buf.push(ty);
    buf.extend_from_slice(payload);
    w.write_all(&buf)
}

pub fn read_msg<R: Read>(r: &mut R) -> io::Result<(u8, Vec<u8>)> {
    let mut h = [0u8; 4];
    r.read_exact(&mut h)?;
    let len = u32::from_be_bytes(h) as usize;
    if len == 0 || len > MAX_MSG {
        return Err(io::Error::new(io::ErrorKind::InvalidData, "bad message length"));
    }
    let mut ty = [0u8; 1];
    r.read_exact(&mut ty)?;
    let mut payload = vec![0u8; len - 1];
    r.read_exact(&mut payload)?;
    Ok((ty[0], payload))
}

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub struct Hello {
    pub version: u8,
    pub width: u16,
    pub height: u16,
}
impl Hello {
    pub fn parse(p: &[u8]) -> Option<Hello> {
        if p.len() < 5 {
            return None;
        }
        Some(Hello {
            version: p[0],
            width: u16::from_be_bytes([p[1], p[2]]),
            height: u16::from_be_bytes([p[3], p[4]]),
        })
    }
    pub fn encode(&self) -> [u8; 5] {
        let w = self.width.to_be_bytes();
        let h = self.height.to_be_bytes();
        [self.version, w[0], w[1], h[0], h[1]]
    }
}

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub struct Touch {
    pub action: u8,
    pub x: u16,
    pub y: u16,
}
impl Touch {
    pub fn parse(p: &[u8]) -> Option<Touch> {
        if p.len() < 5 {
            return None;
        }
        Some(Touch {
            action: p[0],
            x: u16::from_be_bytes([p[1], p[2]]),
            y: u16::from_be_bytes([p[3], p[4]]),
        })
    }
}

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub struct Config {
    pub quality: u8,
    pub fps: u8,
    pub scale: u8,
}
impl Config {
    pub fn parse(p: &[u8]) -> Option<Config> {
        if p.len() < 2 {
            return None;
        }
        Some(Config {
            quality: p[0].clamp(10, 95),
            fps: if p[1] == 0 { 0 } else { p[1].clamp(5, 60) },
            scale: p.get(2).copied().unwrap_or(100).clamp(25, 100),
        })
    }
}

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub struct Mouse {
    pub kind: u8,
    pub a: i16,
    pub b: i16,
}
impl Mouse {
    pub fn parse(p: &[u8]) -> Option<Mouse> {
        if p.len() < 5 {
            return None;
        }
        Some(Mouse { kind: p[0], a: i16::from_be_bytes([p[1], p[2]]), b: i16::from_be_bytes([p[3], p[4]]) })
    }
}

#[derive(Debug, PartialEq, Eq, Clone, Copy)]
pub struct Key {
    pub action: u8,
    pub vk: u16,
    pub flags: u8,
}
impl Key {
    pub fn parse(p: &[u8]) -> Option<Key> {
        if p.len() < 4 {
            return None;
        }
        Some(Key { action: p[0], vk: u16::from_be_bytes([p[1], p[2]]), flags: p[3] })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn roundtrip() {
        let mut buf = Vec::new();
        write_msg(&mut buf, T_FRAME, &[1, 2, 3]).unwrap();
        assert_eq!(buf, vec![0, 0, 0, 4, 2, 1, 2, 3]);
        let (t, p) = read_msg(&mut &buf[..]).unwrap();
        assert_eq!((t, p), (T_FRAME, vec![1, 2, 3]));
    }
    #[test]
    fn rejects_bad_len() {
        assert!(read_msg(&mut &[0u8, 0, 0, 0, 1][..]).is_err());
        assert!(read_msg(&mut &[0xffu8, 0xff, 0xff, 0xff, 1][..]).is_err());
    }
    #[test]
    fn hello_touch() {
        let h = Hello { version: 1, width: 1024, height: 768 };
        assert_eq!(Hello::parse(&h.encode()), Some(h));
        assert_eq!(Touch::parse(&[1, 0x80, 0, 0x40, 0]), Some(Touch { action: 1, x: 32768, y: 16384 }));
        assert!(Touch::parse(&[1, 2]).is_none());
    }
    #[test]
    fn config_mouse_key() {
        assert_eq!(Config::parse(&[70, 30, 80]), Some(Config { quality: 70, fps: 30, scale: 80 }));
        assert_eq!(Config::parse(&[70, 0]), Some(Config { quality: 70, fps: 0, scale: 100 }));
        assert_eq!(Config::parse(&[1, 200, 1]), Some(Config { quality: 10, fps: 60, scale: 25 }));
        assert_eq!(Mouse::parse(&[0, 0xff, 0xfe, 0, 5]), Some(Mouse { kind: 0, a: -2, b: 5 }));
        assert_eq!(Key::parse(&[1, 0x00, 0xb3, 1]), Some(Key { action: 1, vk: 0xb3, flags: 1 }));
        assert!(Key::parse(&[1, 2]).is_none());
    }
}
