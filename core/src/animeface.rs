//! Pure-Rust anime face/head detector powered by `lbpcascade_animeface`.
//!
//! Cascade weights (`animeface.bin`) are packed directly from
//! `lbpcascade_animeface.xml` (MIT License, Copyright (C) 2011 nagadomi@nurs.or.jp).
//! Runs in ~10ms on a 512×768 portrait across Windows, iOS, and Android with
//! zero native C++/ML runtime dependencies.

use std::sync::OnceLock;

const CASCADE_BIN: &[u8] = include_bytes!("animeface.bin");

#[derive(Debug, Clone, Copy, PartialEq)]
pub struct FaceRect {
    pub x: f32,
    pub y: f32,
    pub w: f32,
    pub h: f32,
    pub neighbors: usize,
}

/// Normalized square head-avatar crop on an image.
///
/// `cx` and `cy` are in `[0.0, 1.0]` relative to image width and height.
/// `size` is the square side length as a fraction of image width (`side = size * img_w`).
#[derive(Debug, Clone, Copy, PartialEq)]
pub struct HeadCrop {
    pub cx: f32,
    pub cy: f32,
    pub size: f32,
    pub detected: bool,
}

impl HeadCrop {
    pub fn fallback() -> Self {
        Self {
            cx: 0.5,
            cy: 0.26,
            size: 0.44,
            detected: false,
        }
    }

    /// Clamp crop center/size so the square stays within the image bounds.
    pub fn clamped(mut self, img_w: f32, img_h: f32) -> Self {
        let w = img_w.max(1.0);
        let h = img_h.max(1.0);
        let max_size = (h / w).min(1.0);
        self.size = self.size.clamp(0.16, max_size.max(0.16));
        let half_x = (self.size * 0.5).min(0.5);
        let half_y = ((self.size * w / h) * 0.5).min(0.5);
        self.cx = self.cx.clamp(half_x, 1.0 - half_x);
        self.cy = self.cy.clamp(half_y, 1.0 - half_y);
        self
    }
}

struct Feature {
    x: usize,
    y: usize,
    w: usize,
    h: usize,
}

struct Weak {
    feat_idx: usize,
    subsets: [u32; 8],
    leaf0: f32,
    leaf1: f32,
}

struct Stage {
    threshold: f32,
    weaks: Vec<Weak>,
}

struct Cascade {
    win_w: usize,
    win_h: usize,
    features: Vec<Feature>,
    stages: Vec<Stage>,
}

fn cascade() -> &'static Cascade {
    static INSTANCE: OnceLock<Cascade> = OnceLock::new();
    INSTANCE.get_or_init(|| parse_cascade(CASCADE_BIN))
}

fn parse_cascade(bytes: &[u8]) -> Cascade {
    let mut off = 0usize;
    let read_u8 = |off: &mut usize| -> u8 {
        let v = bytes[*off];
        *off += 1;
        v
    };
    let read_u16 = |off: &mut usize| -> u16 {
        let v = u16::from_le_bytes([bytes[*off], bytes[*off + 1]]);
        *off += 2;
        v
    };
    let read_u32 = |off: &mut usize| -> u32 {
        let v = u32::from_le_bytes([
            bytes[*off],
            bytes[*off + 1],
            bytes[*off + 2],
            bytes[*off + 3],
        ]);
        *off += 4;
        v
    };
    let read_f32 = |off: &mut usize| -> f32 { f32::from_bits(read_u32(off)) };

    let win_w = read_u8(&mut off) as usize;
    let win_h = read_u8(&mut off) as usize;
    let num_features = read_u16(&mut off) as usize;
    let num_stages = read_u16(&mut off) as usize;

    let mut features = Vec::with_capacity(num_features);
    for _ in 0..num_features {
        let x = read_u8(&mut off) as usize;
        let y = read_u8(&mut off) as usize;
        let w = read_u8(&mut off) as usize;
        let h = read_u8(&mut off) as usize;
        features.push(Feature { x, y, w, h });
    }

    let mut stages = Vec::with_capacity(num_stages);
    for _ in 0..num_stages {
        let threshold = read_f32(&mut off);
        let num_weaks = read_u16(&mut off) as usize;
        let mut weaks = Vec::with_capacity(num_weaks);
        for _ in 0..num_weaks {
            let feat_idx = read_u16(&mut off) as usize;
            let mut subsets = [0u32; 8];
            for s in &mut subsets {
                *s = read_u32(&mut off);
            }
            let leaf0 = read_f32(&mut off);
            let leaf1 = read_f32(&mut off);
            weaks.push(Weak {
                feat_idx,
                subsets,
                leaf0,
                leaf1,
            });
        }
        stages.push(Stage { threshold, weaks });
    }

    Cascade {
        win_w,
        win_h,
        features,
        stages,
    }
}

fn resize_gray(src: &[u8], sw: usize, sh: usize, dw: usize, dh: usize) -> Vec<u8> {
    let mut dst = vec![0u8; dw * dh];
    let sx_scale = sw as f32 / dw as f32;
    let sy_scale = sh as f32 / dh as f32;
    for y in 0..dh {
        let fy = ((y as f32 + 0.5) * sy_scale - 0.5).clamp(0.0, (sh - 1) as f32);
        let y0 = fy.floor() as usize;
        let y1 = (y0 + 1).min(sh - 1);
        let wy = fy - y0 as f32;
        let row0 = y0 * sw;
        let row1 = y1 * sw;
        for x in 0..dw {
            let fx = ((x as f32 + 0.5) * sx_scale - 0.5).clamp(0.0, (sw - 1) as f32);
            let x0 = fx.floor() as usize;
            let x1 = (x0 + 1).min(sw - 1);
            let wx = fx - x0 as f32;
            let v00 = src[row0 + x0] as f32;
            let v01 = src[row0 + x1] as f32;
            let v10 = src[row1 + x0] as f32;
            let v11 = src[row1 + x1] as f32;
            let top = v00 + (v01 - v00) * wx;
            let bot = v10 + (v11 - v10) * wx;
            dst[y * dw + x] = (top + (bot - top) * wy).round().clamp(0.0, 255.0) as u8;
        }
    }
    dst
}

fn build_integral(gray: &[u8], w: usize, h: usize) -> Vec<u32> {
    let stride = w + 1;
    let mut ii = vec![0u32; stride * (h + 1)];
    for y in 0..h {
        let mut row_sum = 0u32;
        let src_row = y * w;
        let prev_row = y * stride;
        let cur_row = (y + 1) * stride;
        for x in 0..w {
            row_sum += gray[src_row + x] as u32;
            ii[cur_row + x + 1] = ii[prev_row + x + 1] + row_sum;
        }
    }
    ii
}

#[inline(always)]
fn eval_lbp(ii: &[u32], stride: usize, wx: usize, wy: usize, f: &Feature) -> usize {
    let x0 = wx + f.x;
    let x1 = x0 + f.w;
    let x2 = x1 + f.w;
    let x3 = x2 + f.w;
    let r0 = (wy + f.y) * stride;
    let r1 = (wy + f.y + f.h) * stride;
    let r2 = (wy + f.y + 2 * f.h) * stride;
    let r3 = (wy + f.y + 3 * f.h) * stride;

    let p00 = ii[r0 + x0];
    let p01 = ii[r0 + x1];
    let p02 = ii[r0 + x2];
    let p03 = ii[r0 + x3];

    let p10 = ii[r1 + x0];
    let p11 = ii[r1 + x1];
    let p12 = ii[r1 + x2];
    let p13 = ii[r1 + x3];

    let p20 = ii[r2 + x0];
    let p21 = ii[r2 + x1];
    let p22 = ii[r2 + x2];
    let p23 = ii[r2 + x3];

    let p30 = ii[r3 + x0];
    let p31 = ii[r3 + x1];
    let p32 = ii[r3 + x2];
    let p33 = ii[r3 + x3];

    let cval = p22 + p11 - p21 - p12;
    let v0 = p11 + p00 - p10 - p01;
    let v1 = p12 + p01 - p11 - p02;
    let v2 = p13 + p02 - p12 - p03;
    let v3 = p21 + p10 - p20 - p11;
    let v5 = p23 + p12 - p22 - p13;
    let v6 = p31 + p20 - p30 - p21;
    let v7 = p32 + p21 - p31 - p22;
    let v8 = p33 + p22 - p32 - p23;

    ((usize::from(v0 >= cval)) << 7)
        | ((usize::from(v1 >= cval)) << 6)
        | ((usize::from(v2 >= cval)) << 5)
        | ((usize::from(v5 >= cval)) << 4)
        | ((usize::from(v8 >= cval)) << 3)
        | ((usize::from(v7 >= cval)) << 2)
        | ((usize::from(v6 >= cval)) << 1)
        | usize::from(v3 >= cval)
}

#[inline(always)]
fn eval_window(c: &Cascade, ii: &[u32], stride: usize, wx: usize, wy: usize) -> bool {
    for stage in &c.stages {
        let mut sum = 0.0f32;
        for w in &stage.weaks {
            let code = eval_lbp(ii, stride, wx, wy, &c.features[w.feat_idx]);
            let is_left = (w.subsets[code >> 5] & (1u32 << (code & 31))) != 0;
            sum += if is_left { w.leaf0 } else { w.leaf1 };
        }
        if sum < stage.threshold {
            return false;
        }
    }
    true
}

fn group_rects(raw: &[(f32, f32, f32, f32)], min_neighbors: usize) -> Vec<FaceRect> {
    let n = raw.len();
    if n == 0 {
        return Vec::new();
    }
    let mut parent: Vec<usize> = (0..n).collect();
    fn find(parent: &mut [usize], mut i: usize) -> usize {
        while parent[i] != i {
            parent[i] = parent[parent[i]];
            i = parent[i];
        }
        i
    }
    for i in 0..n {
        let (x1, y1, w1, h1) = raw[i];
        for j in (i + 1)..n {
            let (x2, y2, w2, h2) = raw[j];
            let delta = 0.25 * (w1.min(w2) + h1.min(h2)) * 0.5;
            if (x1 - x2).abs() <= delta
                && (y1 - y2).abs() <= delta
                && (x1 + w1 - (x2 + w2)).abs() <= delta
                && (y1 + h1 - (y2 + h2)).abs() <= delta
            {
                let ri = find(&mut parent, i);
                let rj = find(&mut parent, j);
                if ri != rj {
                    parent[rj] = ri;
                }
            }
        }
    }
    let mut sums = vec![(0.0f32, 0.0f32, 0.0f32, 0.0f32, 0usize); n];
    for i in 0..n {
        let r = find(&mut parent, i);
        let s = &mut sums[r];
        s.0 += raw[i].0;
        s.1 += raw[i].1;
        s.2 += raw[i].2;
        s.3 += raw[i].3;
        s.4 += 1;
    }
    let mut out = Vec::new();
    for (sx, sy, sw, sh, cnt) in sums {
        if cnt >= min_neighbors {
            let k = cnt as f32;
            out.push(FaceRect {
                x: sx / k,
                y: sy / k,
                w: sw / k,
                h: sh / k,
                neighbors: cnt,
            });
        }
    }
    out
}

/// Detect anime faces in a grayscale image.
pub fn detect_faces(gray: &[u8], width: usize, height: usize) -> Vec<FaceRect> {
    if width < 24 || height < 24 || gray.len() < width * height {
        return Vec::new();
    }
    let c = cascade();
    let mut raw: Vec<(f32, f32, f32, f32)> = Vec::new();
    // Start pyramid around 320px wide so even full-body portraits (~38px face)
    // get multi-scale hits while staying under ~35ms on 512×768.
    let mut scale = (width as f32 / 320.0).max(1.0);
    let scale_factor = 1.1f32;

    loop {
        let sw = (width as f32 / scale).round() as usize;
        let sh = (height as f32 / scale).round() as usize;
        if sw < c.win_w || sh < c.win_h {
            break;
        }
        let scaled = if sw == width && sh == height {
            gray.to_vec()
        } else {
            resize_gray(gray, width, height, sw, sh)
        };
        let ii = build_integral(&scaled, sw, sh);
        let stride = sw + 1;
        let step = if scale < 1.5 { 2 } else { 1 };
        let max_y = sh - c.win_h;
        let max_x = sw - c.win_w;
        let mut wy = 0usize;
        while wy <= max_y {
            let mut wx = 0usize;
            while wx <= max_x {
                if eval_window(c, &ii, stride, wx, wy) {
                    raw.push((
                        wx as f32 * scale,
                        wy as f32 * scale,
                        c.win_w as f32 * scale,
                        c.win_h as f32 * scale,
                    ));
                }
                wx += step;
            }
            wy += step;
        }
        scale *= scale_factor;
    }

    let mut grouped = group_rects(&raw, 3);
    grouped.sort_by(|a, b| {
        let score = |f: &FaceRect| -> f32 {
            let cx = (f.x + f.w * 0.5) / width as f32;
            let cy = (f.y + f.h * 0.5) / height as f32;
            let upper_bonus = if cy <= 0.65 { 1.35 } else { 0.80 };
            let center_bonus = 1.15 - 0.45 * (cx - 0.5).abs();
            let size_ratio = f.w / width as f32;
            let size_bonus = if (0.10..=0.72).contains(&size_ratio) {
                1.2
            } else {
                0.8
            };
            f.neighbors as f32 * upper_bonus * center_bonus * size_bonus
        };
        score(b).total_cmp(&score(a))
    });
    grouped
}

/// Detect the primary character's head crop from a grayscale image.
pub fn detect_head_gray(gray: &[u8], width: usize, height: usize) -> HeadCrop {
    let w = width as f32;
    let h = height as f32;
    let faces = detect_faces(gray, width, height);
    let Some(best) = faces.first() else {
        return HeadCrop::fallback().clamped(w, h);
    };
    let cx = (best.x + best.w * 0.5) / w;
    // Shift slightly upward so hair top and chin both sit nicely in a circle.
    let cy = (best.y + best.h * 0.42) / h;
    let size = (best.w.max(best.h) * 1.48) / w;
    HeadCrop {
        cx,
        cy,
        size,
        detected: true,
    }
    .clamped(w, h)
}

/// Decode a PNG from bytes and detect the primary character's head crop.
pub fn detect_head_png_bytes(bytes: &[u8]) -> Result<HeadCrop, String> {
    let mut decoder = png::Decoder::new(std::io::Cursor::new(bytes));
    decoder.set_transformations(png::Transformations::EXPAND | png::Transformations::STRIP_16);
    let mut reader = decoder
        .read_info()
        .map_err(|e| format!("PNG 解析失败: {e}"))?;
    let mut buf = vec![0u8; reader.output_buffer_size()];
    let info = reader
        .next_frame(&mut buf)
        .map_err(|e| format!("PNG 解码失败: {e}"))?;
    let data = &buf[..info.buffer_size()];
    let width = info.width as usize;
    let height = info.height as usize;
    let pixels = width * height;
    let mut gray = Vec::with_capacity(pixels);
    match info.color_type {
        png::ColorType::Grayscale => {
            gray.extend_from_slice(&data[..pixels]);
        }
        png::ColorType::GrayscaleAlpha => {
            for px in data.chunks_exact(2).take(pixels) {
                gray.push(px[0]);
            }
        }
        png::ColorType::Rgb => {
            for px in data.chunks_exact(3).take(pixels) {
                let y = (77u32 * px[0] as u32 + 150u32 * px[1] as u32 + 29u32 * px[2] as u32) >> 8;
                gray.push(y as u8);
            }
        }
        png::ColorType::Rgba => {
            for px in data.chunks_exact(4).take(pixels) {
                let y = (77u32 * px[0] as u32 + 150u32 * px[1] as u32 + 29u32 * px[2] as u32) >> 8;
                gray.push(y as u8);
            }
        }
        other => return Err(format!("不支持的 PNG 色彩格式: {other:?}")),
    }
    Ok(detect_head_gray(&gray, width, height))
}

/// Detect the primary character's head crop from a PNG file on disk.
pub fn detect_head_png_file(path: &std::path::Path) -> Result<HeadCrop, String> {
    let bytes = std::fs::read(path).map_err(|e| format!("读取图片失败: {e}"))?;
    detect_head_png_bytes(&bytes)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cascade_parses_cleanly() {
        let c = cascade();
        assert_eq!((c.win_w, c.win_h), (24, 24));
        assert_eq!(c.stages.len(), 20);
        assert_eq!(c.features.len(), 642);
    }

    #[test]
    fn fallback_is_clamped_within_bounds() {
        let crop = HeadCrop {
            cx: 0.02,
            cy: 0.99,
            size: 0.5,
            detected: true,
        }
        .clamped(512.0, 768.0);
        assert!(crop.cx >= 0.25 - 1e-4);
        assert!(crop.cy <= 1.0 - (0.5 * 512.0 / 768.0) * 0.5 + 1e-4);
    }

    /// Manual verification against real Counterfeit V3 covers/plates on disk (read-only).
    #[test]
    #[ignore]
    fn bench_on_local_images() {
        let appdata = std::env::var("APPDATA").unwrap();
        let dir = std::path::PathBuf::from(appdata).join("com.novel").join("novel").join("covers");
        let mut total = 0;
        let mut hits = 0;
        for entry in std::fs::read_dir(&dir).unwrap().flatten() {
            let p = entry.path();
            if p.extension().is_some_and(|e| e == "png") {
                total += 1;
                let t = std::time::Instant::now();
                let crop = detect_head_png_file(&p).unwrap();
                let ms = t.elapsed().as_millis();
                if crop.detected {
                    hits += 1;
                }
                println!(
                    "{}: detected={} cx={:.3} cy={:.3} size={:.3} ({}ms)",
                    p.file_name().unwrap().to_string_lossy(),
                    crop.detected,
                    crop.cx,
                    crop.cy,
                    crop.size,
                    ms
                );
            }
        }
        println!("Total: {hits}/{total} detected");
    }
}
