//! The PC's real pointer shape for the phone (docs/remote-desktop/14): DXGI hands it out in one of
//! three formats; the phone gets straight RGBA plus the hotspot, in message 131 on `ctl`:
//!   131, width u16, height u16, hot_x u16, hot_y u16, RGBA (width * height * 4)
//! Inverting pixels (XOR with the screen) have no RGBA equivalent: they are drawn black, which still
//! reads as the usual text cursor (I-beam) on the phone.

/// Largest shape sent (a 4K-scaled cursor is ~128 px); larger ones are skipped.
pub const MAX_SIDE: u32 = 128;

pub const MONOCHROME: u32 = 1;
pub const COLOR: u32 = 2;
pub const MASKED_COLOR: u32 = 4;

/// A shape ready to send.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Shape { pub width: u32, pub height: u32, pub hot_x: u32, pub hot_y: u32, pub rgba: Vec<u8> }

impl Shape {
    pub fn message(&self) -> Vec<u8> {
        let mut m = Vec::with_capacity(9 + self.rgba.len());
        m.push(131);
        for v in [self.width, self.height, self.hot_x, self.hot_y] { m.extend_from_slice(&(v as u16).to_le_bytes()); }
        m.extend_from_slice(&self.rgba);
        m
    }
}

/// Converts DXGI's pointer shape buffer. `height` is DXGI's: for monochrome it covers both masks.
pub fn convert(kind: u32, width: u32, height: u32, pitch: u32, hot: (i32, i32), buf: &[u8]) -> Option<Shape> {
    let h = if kind == MONOCHROME { height / 2 } else { height };
    if width == 0 || h == 0 || width > MAX_SIDE || h > MAX_SIDE { return None; }
    let (w, pitch) = (width as usize, pitch as usize);
    let mut rgba = vec![0u8; w * h as usize * 4];
    match kind {
        MONOCHROME => {
            // AND mask (h rows) then XOR mask (h rows), 1 bit per pixel, most significant bit first.
            if pitch * height as usize > buf.len() { return None; }
            let bit = |row: usize, x: usize| (buf[row * pitch + x / 8] >> (7 - x % 8)) & 1;
            for y in 0..h as usize {
                for x in 0..w {
                    let (and, xor) = (bit(y, x), bit(y + h as usize, x));
                    let px = match (and, xor) {
                        (0, 0) => [0, 0, 0, 255],       // black
                        (0, 1) => [255, 255, 255, 255], // white
                        (1, 0) => [0, 0, 0, 0],         // transparent
                        _ => [0, 0, 0, 255],            // inverts the screen: drawn black
                    };
                    rgba[(y * w + x) * 4..][..4].copy_from_slice(&px);
                }
            }
        }
        COLOR | MASKED_COLOR => {
            // 32-bit BGRA rows.
            if pitch < w * 4 || pitch * h as usize > buf.len() { return None; }
            for y in 0..h as usize {
                for x in 0..w {
                    let s = &buf[y * pitch + x * 4..][..4];
                    let (b, g, r, a) = (s[0], s[1], s[2], s[3]);
                    let px = if kind == COLOR {
                        [r, g, b, a]
                    } else if a == 0 {
                        [r, g, b, 255] // masked color: alpha 0 = this color
                    } else if (r, g, b) == (0, 0, 0) {
                        [0, 0, 0, 0] // XOR with black leaves the screen as it is
                    } else {
                        [0, 0, 0, 255] // inverts the screen: drawn black
                    };
                    rgba[(y * w + x) * 4..][..4].copy_from_slice(&px);
                }
            }
        }
        _ => return None,
    }
    let hot_x = hot.0.clamp(0, width as i32 - 1) as u32;
    let hot_y = hot.1.clamp(0, h as i32 - 1) as u32;
    Some(Shape { width, height: h, hot_x, hot_y, rgba })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn monochrome_masks() {
        // 8x1: AND row then XOR row. Pixels: 0 black, 1 white, 2 transparent, 3 invert, rest transparent.
        let and = 0b0011_1111u8;
        let xor = 0b0101_0000u8;
        let s = convert(MONOCHROME, 8, 2, 1, (0, 0), &[and, xor]).unwrap();
        assert_eq!((s.width, s.height), (8, 1));
        assert_eq!(&s.rgba[0..4], &[0, 0, 0, 255]);
        assert_eq!(&s.rgba[4..8], &[255, 255, 255, 255]);
        assert_eq!(&s.rgba[8..12], &[0, 0, 0, 0]);
        assert_eq!(&s.rgba[12..16], &[0, 0, 0, 255]);
    }
    #[test]
    fn color_and_masked_color() {
        let c = convert(COLOR, 1, 1, 4, (5, 5), &[10, 20, 30, 128]).unwrap();
        assert_eq!(c.rgba, vec![30, 20, 10, 128]);
        assert_eq!((c.hot_x, c.hot_y), (0, 0), "hotspot kept inside");
        assert_eq!(convert(MASKED_COLOR, 1, 1, 4, (0, 0), &[10, 20, 30, 0]).unwrap().rgba, vec![30, 20, 10, 255]);
        assert_eq!(convert(MASKED_COLOR, 1, 1, 4, (0, 0), &[0, 0, 0, 255]).unwrap().rgba, vec![0, 0, 0, 0]);
    }
    #[test]
    fn bounds() {
        assert!(convert(COLOR, 2, 2, 8, (0, 0), &[0; 8]).is_none(), "buffer too short");
        assert!(convert(COLOR, MAX_SIDE + 1, 1, (MAX_SIDE + 1) * 4, (0, 0), &vec![0; ((MAX_SIDE + 1) * 4) as usize]).is_none());
        assert!(convert(9, 1, 1, 4, (0, 0), &[0; 4]).is_none());
        let m = convert(COLOR, 2, 1, 8, (1, 0), &[0; 8]).unwrap().message();
        assert_eq!(&m[..9], &[131, 2, 0, 1, 0, 1, 0, 0, 0]);
        assert_eq!(m.len(), 9 + 8);
    }
}
