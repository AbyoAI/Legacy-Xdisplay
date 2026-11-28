//! Turn iPad input into Windows input (SendInput): touch -> absolute mouse, trackpad -> relative mouse,
//! wheel, keys (virtual-key codes, including media keys) and Unicode text.
use windows::Win32::UI::Input::KeyboardAndMouse::*;
use windows::Win32::UI::WindowsAndMessaging::*;

pub fn init() {
    // Physical pixels everywhere, so DXGI coordinates and SendInput coordinates agree.
    unsafe {
        let _ = SetProcessDPIAware();
    }
}

fn send(inp: &[INPUT]) {
    unsafe {
        SendInput(inp, std::mem::size_of::<INPUT>() as i32);
    }
}

fn mouse_in(dx: i32, dy: i32, data: i32, flags: MOUSE_EVENT_FLAGS) -> INPUT {
    INPUT {
        r#type: INPUT_MOUSE,
        Anonymous: INPUT_0 { mi: MOUSEINPUT { dx, dy, mouseData: data as u32, dwFlags: flags, time: 0, dwExtraInfo: 0 } },
    }
}

/// `action`: 0 = down, 1 = move, 2 = up. `nx`/`ny`: 0..65535 across the captured monitor.
pub fn touch(action: u8, nx: u16, ny: u16, rect: (i32, i32, i32, i32)) {
    let (l, t, r, b) = rect;
    let w = (r - l).max(1) as i64;
    let h = (b - t).max(1) as i64;
    let ax = l as i64 + nx as i64 * (w - 1) / 65535;
    let ay = t as i64 + ny as i64 * (h - 1) / 65535;
    unsafe {
        let vx = GetSystemMetrics(SM_XVIRTUALSCREEN) as i64;
        let vy = GetSystemMetrics(SM_YVIRTUALSCREEN) as i64;
        let vw = (GetSystemMetrics(SM_CXVIRTUALSCREEN) as i64).max(2);
        let vh = (GetSystemMetrics(SM_CYVIRTUALSCREEN) as i64).max(2);
        let dx = ((ax - vx) * 65535 / (vw - 1)) as i32;
        let dy = ((ay - vy) * 65535 / (vh - 1)) as i32;
        let mut flags = MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK | MOUSEEVENTF_MOVE;
        match action {
            0 => flags |= MOUSEEVENTF_LEFTDOWN,
            2 => flags |= MOUSEEVENTF_LEFTUP,
            _ => {}
        }
        send(&[mouse_in(dx, dy, 0, flags)]);
    }
}

/// kind 0 = relative move, 1 = button down, 2 = button up, 3 = wheel.
pub fn mouse(kind: u8, a: i16, b: i16) {
    match kind {
        0 => send(&[mouse_in(a as i32, b as i32, 0, MOUSEEVENTF_MOVE)]),
        1 | 2 => {
            let down = kind == 1;
            let f = match (a, down) {
                (1, true) => MOUSEEVENTF_RIGHTDOWN,
                (1, false) => MOUSEEVENTF_RIGHTUP,
                (2, true) => MOUSEEVENTF_MIDDLEDOWN,
                (2, false) => MOUSEEVENTF_MIDDLEUP,
                (_, true) => MOUSEEVENTF_LEFTDOWN,
                (_, false) => MOUSEEVENTF_LEFTUP,
            };
            send(&[mouse_in(0, 0, 0, f)]);
        }
        3 => {
            if a != 0 {
                send(&[mouse_in(0, 0, a as i32, MOUSEEVENTF_WHEEL)]);
            }
            if b != 0 {
                send(&[mouse_in(0, 0, b as i32, MOUSEEVENTF_HWHEEL)]);
            }
        }
        _ => {}
    }
}

fn key_in(vk: u16, scan: u16, flags: KEYBD_EVENT_FLAGS) -> INPUT {
    INPUT {
        r#type: INPUT_KEYBOARD,
        Anonymous: INPUT_0 { ki: KEYBDINPUT { wVk: VIRTUAL_KEY(vk), wScan: scan, dwFlags: flags, time: 0, dwExtraInfo: 0 } },
    }
}

/// `action`: 0 = down, 1 = up. `flags` bit0 = extended key (arrows, Win, Ins/Del/Home/End/PgUp/PgDn...).
pub fn key(action: u8, vk: u16, flags: u8) {
    let mut f = KEYBD_EVENT_FLAGS(0);
    if action != 0 {
        f |= KEYEVENTF_KEYUP;
    }
    if flags & 1 != 0 {
        f |= KEYEVENTF_EXTENDEDKEY;
    }
    let scan = unsafe { MapVirtualKeyW(vk as u32, MAPVK_VK_TO_VSC) } as u16;
    send(&[key_in(vk, scan, f)]);
}

/// Type arbitrary text (any language) regardless of the PC keyboard layout.
pub fn text(s: &str) {
    for u in s.chars().take(128).collect::<String>().encode_utf16() {
        send(&[key_in(0, u, KEYEVENTF_UNICODE), key_in(0, u, KEYEVENTF_UNICODE | KEYEVENTF_KEYUP)]);
    }
}
