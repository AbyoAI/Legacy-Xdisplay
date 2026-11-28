//! Fast BGRA downscaler (2x2 sample average per output pixel). No allocations in the hot loop
//! other than two small index tables.

/// Largest size that fits inside `tw` x `th` while keeping aspect ratio; never upscales.
pub fn fit(sw: u32, sh: u32, tw: u32, th: u32) -> (u32, u32) {
    if sw == 0 || sh == 0 || tw == 0 || th == 0 {
        return (sw, sh);
    }
    let s = (tw as f64 / sw as f64).min(th as f64 / sh as f64).min(1.0);
    let dw = ((sw as f64 * s).round() as u32).max(1);
    let dh = ((sh as f64 * s).round() as u32).max(1);
    (dw, dh)
}

/// Scale `src` (BGRA, `pitch` bytes per row, `sw` x `sh`) to `dw` x `dh`, writing tight BGRA to `dst`.
pub fn scale_bgra(src: &[u8], sw: usize, sh: usize, pitch: usize, dst: &mut Vec<u8>, dw: usize, dh: usize) {
    dst.resize(dw * dh * 4, 0);
    if dw == sw && dh == sh {
        for y in 0..sh {
            dst[y * dw * 4..(y + 1) * dw * 4].copy_from_slice(&src[y * pitch..y * pitch + sw * 4]);
        }
        return;
    }
    let xa: Vec<usize> = (0..dw).map(|x| (((x * 4 + 1) * sw) / (4 * dw)).min(sw - 1) * 4).collect();
    let xb: Vec<usize> = (0..dw).map(|x| (((x * 4 + 3) * sw) / (4 * dw)).min(sw - 1) * 4).collect();
    for y in 0..dh {
        let ya = (((y * 4 + 1) * sh) / (4 * dh)).min(sh - 1);
        let yb = (((y * 4 + 3) * sh) / (4 * dh)).min(sh - 1);
        let r0 = &src[ya * pitch..ya * pitch + sw * 4];
        let r1 = &src[yb * pitch..yb * pitch + sw * 4];
        let out = &mut dst[y * dw * 4..(y + 1) * dw * 4];
        for x in 0..dw {
            let (a, b) = (xa[x], xb[x]);
            let o = &mut out[x * 4..x * 4 + 4];
            for c in 0..4 {
                let s = r0[a + c] as u32 + r0[b + c] as u32 + r1[a + c] as u32 + r1[b + c] as u32;
                o[c] = (s >> 2) as u8;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn fit_keeps_aspect_and_never_upscales() {
        assert_eq!(fit(1920, 1080, 1024, 768), (1024, 576));
        assert_eq!(fit(800, 600, 1024, 768), (800, 600));
        assert_eq!(fit(1000, 2000, 500, 500), (250, 500));
        assert_eq!(fit(1920, 1080, 0, 0), (1920, 1080));
    }
    #[test]
    fn flat_color_stays_flat_with_pitch() {
        let (sw, sh, pitch) = (64usize, 48usize, 64 * 4 + 16);
        let mut src = vec![0u8; pitch * sh];
        for y in 0..sh {
            for x in 0..sw {
                src[y * pitch + x * 4..y * pitch + x * 4 + 4].copy_from_slice(&[10, 20, 30, 255]);
            }
        }
        let mut dst = Vec::new();
        scale_bgra(&src, sw, sh, pitch, &mut dst, 32, 24);
        assert_eq!(dst.len(), 32 * 24 * 4);
        assert!(dst.chunks(4).all(|p| p == [10, 20, 30, 255]));
        scale_bgra(&src, sw, sh, pitch, &mut dst, sw, sh);
        assert!(dst.chunks(4).all(|p| p == [10, 20, 30, 255]));
    }
    #[test]
    fn half_split_is_preserved() {
        let (sw, sh) = (100usize, 10usize);
        let mut src = vec![0u8; sw * sh * 4];
        for y in 0..sh {
            for x in 0..sw {
                let v = if x < 50 { 0 } else { 255 };
                src[(y * sw + x) * 4..(y * sw + x) * 4 + 4].copy_from_slice(&[v, v, v, 255]);
            }
        }
        let mut dst = Vec::new();
        scale_bgra(&src, sw, sh, sw * 4, &mut dst, 50, 5);
        assert_eq!(dst[0], 0);
        assert_eq!(dst[49 * 4], 255);
    }
}
