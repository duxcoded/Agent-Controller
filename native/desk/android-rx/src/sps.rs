//! H.264 SPS picture size (R1d-2f), platform-independent so it can be tested on the PC:
//! `rustc --edition 2021 --test src/sps.rs -o target/sps-test.exe && target/sps-test.exe`
//!
//! Used to open a fresh decoder before the stream grows (the F-52A decoder errors on a larger SPS). Malformed
//! input returns None (Codex R1d-2f review: bounded Exp-Golomb, checked arithmetic, real start codes only).

/// Picture size (after cropping) of the first SPS in an Annex-B access unit.
pub fn sps_size(au: &[u8]) -> Option<(u32, u32)> {
    let starts = start_codes(au);
    for (n, &(_, payload)) in starts.iter().enumerate() {
        if payload < au.len() && au[payload] & 0x1f == 7 {
            let end = starts.get(n + 1).map_or(au.len(), |&(sc, _)| sc);
            return parse_sps(au.get(payload + 1..end)?);
        }
    }
    None
}

/// (start code offset, NAL payload offset) of each 00 00 01 / 00 00 00 01 start code.
fn start_codes(au: &[u8]) -> Vec<(usize, usize)> {
    let mut v = Vec::new();
    let mut i = 0;
    while i + 2 < au.len() {
        if au[i] == 0 && au[i + 1] == 0 && au[i + 2] == 1 {
            let sc = if i > 0 && au[i - 1] == 0 { i - 1 } else { i };
            v.push((sc, i + 3));
            i += 3;
        } else {
            i += 1;
        }
    }
    v
}

struct Bits {
    d: Vec<u8>,
    pos: usize,
}

impl Bits {
    fn bit(&mut self) -> Option<u32> {
        let b = *self.d.get(self.pos / 8)?;
        self.pos += 1;
        Some(((b >> (7 - (self.pos - 1) % 8)) & 1) as u32)
    }
    fn bits(&mut self, n: u32) -> Option<u32> {
        let mut v = 0u32;
        for _ in 0..n { v = (v << 1) | self.bit()?; }
        Some(v)
    }
    /// Unsigned Exp-Golomb, at most 31 leading zeros (values below 2^31).
    fn ue(&mut self) -> Option<u32> {
        let mut z = 0;
        while self.bit()? == 0 {
            z += 1;
            if z > 30 { return None; }
        }
        Some(((1u64 << z) - 1 + self.bits(z)? as u64) as u32)
    }
    fn se(&mut self) -> Option<i64> {
        let k = self.ue()? as i64;
        Some(if k % 2 == 1 { (k + 1) / 2 } else { -(k / 2) })
    }
}

fn parse_sps(raw: &[u8]) -> Option<(u32, u32)> {
    // Remove emulation-prevention bytes (00 00 03 xx with xx <= 3).
    let mut d = Vec::with_capacity(raw.len());
    let mut zeros = 0;
    for (i, &b) in raw.iter().enumerate() {
        if zeros >= 2 && b == 3 {
            if raw.get(i + 1).is_some_and(|&n| n > 3) { return None; }
            zeros = 0;
            continue;
        }
        zeros = if b == 0 { zeros + 1 } else { 0 };
        d.push(b);
    }
    let mut r = Bits { d, pos: 0 };
    let profile = r.bits(8)?;
    r.bits(16)?; // constraint flags, level
    if r.ue()? > 31 { return None; } // sps id
    let mut chroma = 1u32;
    let mut separate_planes = false;
    if [100, 110, 122, 244, 44, 83, 86, 118, 128, 138, 139, 134, 135].contains(&profile) {
        chroma = r.ue()?;
        if chroma > 3 { return None; }
        if chroma == 3 { separate_planes = r.bit()? == 1; }
        if r.ue()? > 6 || r.ue()? > 6 { return None; } // bit depths
        r.bit()?; // qpprime_y_zero_transform_bypass
        if r.bit()? == 1 {
            for n in 0..if chroma == 3 { 12 } else { 8 } {
                if r.bit()? == 1 {
                    let size = if n < 6 { 16 } else { 64 };
                    let (mut last, mut next) = (8i64, 8i64);
                    for _ in 0..size {
                        if next != 0 {
                            let delta = r.se()?;
                            if !(-128..=127).contains(&delta) { return None; }
                            next = (last + delta + 256) % 256;
                        }
                        if next != 0 { last = next; }
                    }
                }
            }
        }
    }
    if r.ue()? > 12 { return None; } // log2_max_frame_num - 4
    match r.ue()? {
        0 => { if r.ue()? > 12 { return None; } }
        1 => {
            r.bit()?;
            r.se()?;
            r.se()?;
            let n = r.ue()?;
            if n > 255 { return None; }
            for _ in 0..n { r.se()?; }
        }
        2 => {}
        _ => return None,
    }
    if r.ue()? > 16 { return None; } // max_num_ref_frames
    r.bit()?; // gaps allowed
    let w_mbs = r.ue()?.checked_add(1)?;
    let h_units = r.ue()?.checked_add(1)?;
    if w_mbs > 1024 || h_units > 1024 { return None; } // 16384 px: far beyond any real stream here
    let frame_mbs_only = r.bit()?;
    if frame_mbs_only == 0 { r.bit()?; }
    r.bit()?; // direct_8x8
    let (mut cl, mut cr, mut ct, mut cb) = (0u32, 0u32, 0u32, 0u32);
    if r.bit()? == 1 { cl = r.ue()?; cr = r.ue()?; ct = r.ue()?; cb = r.ue()?; }
    let field = 2 - frame_mbs_only;
    // Crop units (H.264 7.4.2.1.1): ChromaArrayType 0 (monochrome or separate planes) vs 4:2:0/4:2:2/4:4:4.
    let chroma_array = if separate_planes { 0 } else { chroma };
    let (cx, cy) = match chroma_array { 0 => (1, field), 1 => (2, 2 * field), 2 => (2, field), _ => (1, field) };
    let w = (w_mbs * 16).checked_sub(cl.checked_add(cr)?.checked_mul(cx)?)?;
    let h = (field * h_units * 16).checked_sub(ct.checked_add(cb)?.checked_mul(cy)?)?;
    if w == 0 || h == 0 { return None; }
    Some((w, h))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn unhex(hex: &str) -> Vec<u8> {
        (0..hex.len()).step_by(2).map(|i| u8::from_str_radix(&hex[i..i + 2], 16).unwrap()).collect()
    }

    #[test]
    fn reads_nvenc_2560x1080() {
        // SPS from desk-bench (NVENC, High, 2560x1080 coded as 2560x1088 with bottom cropping).
        let mut au = vec![0, 0, 0, 1];
        au.extend_from_slice(&unhex("67640033ac2b40140044fcb808800001f40000ea60478e1550"));
        au.extend_from_slice(&[0, 0, 0, 1, 0x68, 0xee, 0x3c, 0x80, 0, 0, 1, 0x65, 0x88, 0x84]);
        assert_eq!(sps_size(&au), Some((2560, 1080)));
    }

    #[test]
    fn no_sps_and_malformed() {
        assert_eq!(sps_size(&[0, 0, 0, 1, 0x65, 0x88]), None);
        assert_eq!(sps_size(&[0, 0, 1, 0x67]), None);
        assert_eq!(sps_size(&[0, 0, 1, 0x67, 0x64, 0, 0x33, 0, 0, 0, 0, 0, 0]), None); // runs out of bits
        let full = unhex("67640033ac2b40140044fcb808800001f40000ea60478e1550");
        for cut in 1..full.len() {
            let mut au = vec![0, 0, 1];
            au.extend_from_slice(&full[..cut]);
            let _ = sps_size(&au); // never panics on truncation
        }
    }
}
