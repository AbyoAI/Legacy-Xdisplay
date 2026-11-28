//! cargo run --release --example bench   - times scale + JPEG encode on a synthetic desktop-like frame.
use jpeg_encoder::{ColorType, Encoder};
use std::time::Instant;
use xdlite::scale;

fn main() {
    let (sw, sh) = (1920usize, 1080usize);
    let mut src = vec![0u8; sw * sh * 4];
    for y in 0..sh {
        for x in 0..sw {
            let i = (y * sw + x) * 4;
            let text = (x / 7 + y / 11) % 5 == 0;
            let v = if text { 30 } else { 235 };
            src[i] = v;
            src[i + 1] = v.wrapping_add((x / 16) as u8);
            src[i + 2] = v.wrapping_sub((y / 16) as u8);
            src[i + 3] = 255;
        }
    }
    for (tw, th) in [(1024u32, 768u32), (1280, 720), (2048, 1536)] {
        let (dw, dh) = scale::fit(sw as u32, sh as u32, tw, th);
        let (mut scaled, mut jpeg) = (Vec::new(), Vec::new());
        let n = 30;
        let (mut ts, mut te) = (0.0, 0.0);
        for _ in 0..n {
            let t = Instant::now();
            scale::scale_bgra(&src, sw, sh, sw * 4, &mut scaled, dw as usize, dh as usize);
            ts += t.elapsed().as_secs_f64();
            jpeg.clear();
            let t = Instant::now();
            Encoder::new(&mut jpeg, 70).encode(&scaled, dw as u16, dh as u16, ColorType::Bgra).unwrap();
            te += t.elapsed().as_secs_f64();
        }
        assert_eq!(&jpeg[..2], &[0xff, 0xd8]);
        assert_eq!(&jpeg[jpeg.len() - 2..], &[0xff, 0xd9]);
        println!("{dw}x{dh}: scale {:.1} ms, jpeg {:.1} ms, {} KB", ts / n as f64 * 1e3, te / n as f64 * 1e3, jpeg.len() / 1024);
    }
}
