//! Best-effort "now playing" info from Windows (System Media Transport Controls).
use windows::Media::Control::GlobalSystemMediaTransportControlsSessionManager as Mgr;
use windows::Win32::System::Com::{CoInitializeEx, COINIT_MULTITHREADED};

pub fn init() {
    unsafe {
        let _ = CoInitializeEx(None, COINIT_MULTITHREADED);
    }
}

/// (status, "title\nartist"); status 1 = playing, 2 = paused/stopped. None if nothing is playing.
pub fn now_playing() -> Option<(u8, String)> {
    let mgr = Mgr::RequestAsync().ok()?.get().ok()?;
    let session = mgr.GetCurrentSession().ok()?;
    let props = session.TryGetMediaPropertiesAsync().ok()?.get().ok()?;
    let title = props.Title().ok()?.to_string();
    let artist = props.Artist().ok()?.to_string();
    let status = session.GetPlaybackInfo().ok()?.PlaybackStatus().ok()?.0;
    if title.is_empty() && artist.is_empty() {
        return None;
    }
    Some((if status == 4 { 1 } else { 2 }, format!("{title}\n{artist}")))
}
