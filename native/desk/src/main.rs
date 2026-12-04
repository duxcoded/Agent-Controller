//! R1a bench (docs/remote-desktop/00-research.md, section 4):
//! DXGI Desktop Duplication -> GPU copy -> NVENC H.264 (D3D11 texture in, no CPU copy),
//! with per-frame timing for each stage.
//!
//! Stages measured (all on this PC's QPC clock, so the differences are exact):
//! - `present->acquire`: DWM presented the frame -> AcquireNextFrame returned it.
//! - `acquire->copied`: CopyResource into the encoder's texture + ReleaseFrame.
//! - `copied->bitstream`: NVENC encode until the bitstream is locked (sync mode).
//! - `present->bitstream`: the sum, i.e. how long after the screen changed the H.264 frame exists.
//!
//! Privacy: the H.264 output is the real screen. It is only written with `--out`, and the
//! bench never decodes or shows frames itself; delete the file after checking it.
#![cfg(windows)]

mod cursor;
mod focus;
mod input;
mod lockstate;
mod nvenc_sys;
mod unlock;
mod webrtc;

use anyhow::{anyhow, bail, Context, Result};
use nvenc_sys as nv;
use std::{ffi::c_void, io::Write, mem::zeroed, ptr::null_mut, time::Instant};
use windows::{
    core::Interface,
    Win32::{
        Foundation::{CloseHandle, HANDLE, HMODULE, WAIT_OBJECT_0},
        System::Threading::{CreateEventW, WaitForSingleObject},
        Graphics::{
            Direct3D::D3D_DRIVER_TYPE_UNKNOWN,
            Direct3D11::*,
            Dxgi::{Common::*, *},
        },
        System::Performance::{QueryPerformanceCounter, QueryPerformanceFrequency},
    },
};

fn qpc() -> i64 {
    let mut v = 0i64;
    // SAFETY: out-parameter only.
    unsafe { QueryPerformanceCounter(&mut v).ok() };
    v
}

#[derive(Clone, Copy, PartialEq)]
enum Input { Argb, Nv12 }

struct Args { seconds: u64, mbps: u32, fps: u32, out: Option<String>, adapter: u32, output: u32,
    input: Input, preset: u32, tuning: String, asynch: bool, label: String, serve: Option<u16>, connect: Option<String>, webrtc: Option<u16>, host_ip: Option<std::net::IpAddr>, peer_ip: Option<std::net::IpAddr>, synthetic: bool, adaptive: bool }

fn args() -> Result<Args> {
    let mut a = Args { seconds: 20, mbps: 12, fps: 60, out: None, adapter: 0, output: 0, input: Input::Argb, preset: 1, tuning: "ull".into(), asynch: false, label: String::new(), serve: None, connect: None, webrtc: None, host_ip: None, peer_ip: None, synthetic: false, adaptive: false };
    let mut it = std::env::args().skip(1);
    while let Some(k) = it.next() {
        let mut v = || it.next().ok_or_else(|| anyhow!("{k} needs a value"));
        match k.as_str() {
            "--seconds" => a.seconds = v()?.parse()?,
            "--mbps" => a.mbps = v()?.parse()?,
            "--fps" => a.fps = v()?.parse()?,
            "--out" => a.out = Some(v()?),
            "--serve" => a.serve = Some(v()?.parse()?),
            "--connect" => a.connect = Some(v()?),
            "--webrtc" => a.webrtc = Some(v()?.parse()?),
            // "auto" (R1d-3a): a socket on every usable interface, plus STUN candidates when DESK_STUN is set.
            "--host-ip" => { let s = v()?; a.host_ip = Some(if s == "auto" { std::net::IpAddr::from([0u8, 0, 0, 0]) } else { s.parse()? }) }
            "--peer-ip" => a.peer_ip = Some(v()?.parse()?),
            "--synthetic" => a.synthetic = true,
            "--adaptive" => a.adaptive = true,
            "--adapter" => a.adapter = v()?.parse()?,
            "--output" => a.output = v()?.parse()?,
            "--input" => a.input = match v()?.as_str() { "argb" => Input::Argb, "nv12" => Input::Nv12, x => bail!("--input argb|nv12, not {x}") },
            "--preset" => a.preset = v()?.parse()?,
            "--tuning" => a.tuning = v()?,
            "--async" => a.asynch = true,
            "--label" => a.label = v()?,
            _ => bail!("unknown argument {k} (use --seconds --mbps --fps --out --adapter --output --input --preset --tuning --async --label)"),
        }
    }
    Ok(a)
}

fn check(s: nv::NVENCSTATUS, what: &str) -> Result<()> {
    if s == nv::NVENCSTATUS::NV_ENC_SUCCESS { Ok(()) } else { Err(anyhow!("{what} failed: {s:?}")) }
}

/// NVENC session bound to a D3D11 device, encoding one registered BGRA texture.
struct Nvenc {
    _lib: libloading::Library,
    f: nv::NV_ENCODE_API_FUNCTION_LIST,
    enc: *mut c_void,
    /// Registered input textures (one per ladder resolution) and their sizes; `cur` is the one being encoded.
    regs: Vec<(nv::NV_ENC_REGISTERED_PTR, u32, u32)>,
    cur: usize,
    bs: nv::NV_ENC_OUTPUT_PTR,
    w: u32,
    h: u32,
    /// Completion event in async mode (Windows only), else null.
    event: HANDLE,
    /// Kept for nvEncReconfigureEncoder (bitrate follows the WebRTC bandwidth estimate, R1d-2).
    cfg: Box<nv::NV_ENC_CONFIG>,
    ip: Box<nv::NV_ENC_INITIALIZE_PARAMS>,
    fps: u32,
    bps: u32,
    /// R1d-2e: > 0 = answer keyframe requests with an intra refresh over this many frames instead of an IDR
    /// (DESK_RECOVERY=intra, DESK_IR_FRAMES); 0 = IDR.
    ir_frames: u32,
}

/// Intra-refresh recovery settings from the environment: (frames per refresh, periodic refresh interval in frames).
fn ir_settings() -> (u32, u32) {
    if std::env::var("DESK_RECOVERY").as_deref() != Ok("intra") { return (0, 0); }
    let get = |k: &str, d: u32| std::env::var(k).ok().and_then(|v| v.parse().ok()).unwrap_or(d);
    (get("DESK_IR_FRAMES", 6).max(1), get("DESK_IR_PERIOD", 600))
}

fn preset_guid(n: u32) -> Result<nv::GUID> {
    Ok(match n {
        1 => nv::NV_ENC_PRESET_P1_GUID, 2 => nv::NV_ENC_PRESET_P2_GUID, 3 => nv::NV_ENC_PRESET_P3_GUID,
        4 => nv::NV_ENC_PRESET_P4_GUID, 5 => nv::NV_ENC_PRESET_P5_GUID, 6 => nv::NV_ENC_PRESET_P6_GUID,
        7 => nv::NV_ENC_PRESET_P7_GUID, _ => bail!("--preset 1..7"),
    })
}

fn tuning(t: &str) -> Result<nv::NV_ENC_TUNING_INFO> {
    Ok(match t {
        "ull" => nv::NV_ENC_TUNING_INFO::NV_ENC_TUNING_INFO_ULTRA_LOW_LATENCY,
        "ll" => nv::NV_ENC_TUNING_INFO::NV_ENC_TUNING_INFO_LOW_LATENCY,
        "hq" => nv::NV_ENC_TUNING_INFO::NV_ENC_TUNING_INFO_HIGH_QUALITY,
        _ => bail!("--tuning ull|ll|hq"),
    })
}

impl Nvenc {
    #[allow(clippy::too_many_arguments)]
    fn new(device: &ID3D11Device, tex: &ID3D11Texture2D, w: u32, h: u32, fps: u32, mbps: u32,
        fmt: nv::NV_ENC_BUFFER_FORMAT, preset: nv::GUID, tuning: nv::NV_ENC_TUNING_INFO, asynch: bool) -> Result<Self> {
        // SAFETY: FFI into the NVIDIA driver following the NVENC programming guide; every struct
        // is zeroed, versioned, and outlives the call that reads it.
        unsafe {
            let lib = libloading::Library::new("nvEncodeAPI64.dll").context("load nvEncodeAPI64.dll")?;
            let mut max = 0u32;
            let getmax: libloading::Symbol<unsafe extern "C" fn(*mut u32) -> nv::NVENCSTATUS> =
                lib.get(b"NvEncodeAPIGetMaxSupportedVersion")?;
            check(getmax(&mut max), "NvEncodeAPIGetMaxSupportedVersion")?;
            let need = (nv::NVENCAPI_MAJOR_VERSION << 4) | nv::NVENCAPI_MINOR_VERSION;
            if max < need { bail!("driver supports NVENC API {:x}, need {:x}", max, need); }
            let create: libloading::Symbol<unsafe extern "C" fn(*mut nv::NV_ENCODE_API_FUNCTION_LIST) -> nv::NVENCSTATUS> =
                lib.get(b"NvEncodeAPICreateInstance")?;
            let mut f: nv::NV_ENCODE_API_FUNCTION_LIST = zeroed();
            f.version = nv::NV_ENCODE_API_FUNCTION_LIST_VER;
            check(create(&mut f), "NvEncodeAPICreateInstance")?;

            let mut op: nv::NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS = zeroed();
            op.version = nv::NV_ENC_OPEN_ENCODE_SESSION_EX_PARAMS_VER;
            op.deviceType = nv::NV_ENC_DEVICE_TYPE::NV_ENC_DEVICE_TYPE_DIRECTX;
            op.device = device.as_raw();
            op.apiVersion = nv::NVENCAPI_VERSION;
            let mut enc = null_mut();
            check(f.nvEncOpenEncodeSessionEx.unwrap()(&mut op, &mut enc), "nvEncOpenEncodeSessionEx")?;

            let mut pc: nv::NV_ENC_PRESET_CONFIG = zeroed();
            pc.version = nv::NV_ENC_PRESET_CONFIG_VER;
            pc.presetCfg.version = nv::NV_ENC_CONFIG_VER;
            check(f.nvEncGetEncodePresetConfigEx.unwrap()(enc, nv::NV_ENC_CODEC_H264_GUID, preset, tuning, &mut pc),
                "nvEncGetEncodePresetConfigEx")?;
            let mut cfg = pc.presetCfg;
            cfg.version = nv::NV_ENC_CONFIG_VER;
            cfg.profileGUID = if std::env::var("DESK_PROFILE").as_deref() == Ok("baseline") { nv::NV_ENC_H264_PROFILE_BASELINE_GUID } else { nv::NV_ENC_H264_PROFILE_HIGH_GUID };
            cfg.gopLength = nv::NVENCAPI_INFINITE_GOPLENGTH;
            cfg.frameIntervalP = 1; // no B-frames
            let bps = mbps * 1_000_000;
            cfg.rcParams.rateControlMode = nv::NV_ENC_PARAMS_RC_MODE::NV_ENC_PARAMS_RC_CBR;
            cfg.rcParams.averageBitRate = bps;
            cfg.rcParams.maxBitRate = bps;
            cfg.rcParams.vbvBufferSize = bps / fps; // one frame of VBV: a starting point to measure, not a proven optimum
            cfg.rcParams.vbvInitialDelay = bps / fps;
            cfg.rcParams.lookaheadDepth = 0;
            let h264 = &mut cfg.encodeCodecConfig.h264Config;
            h264.idrPeriod = nv::NVENCAPI_INFINITE_GOPLENGTH;
            h264.set_repeatSPSPPS(1);
            if std::env::var_os("DESK_NO_VUI_RESTRICT").is_none() {
                // Tell decoders there is no reordering, so they can output each frame at once
                // (R1c: the F-52A decoder held ~8 frames without it).
                h264.h264VUIParameters.bitstreamRestrictionFlag = 1;
                h264.maxNumRefFrames = 1;
            }
            let (ir_frames, ir_period) = ir_settings();
            if ir_frames > 0 {
                // Gradual refresh instead of IDR: no keyframe-sized spike on the wire. A periodic refresh is a safety net.
                h264.set_enableIntraRefresh(1);
                h264.intraRefreshPeriod = ir_period.max(ir_frames + 1);
                h264.intraRefreshCnt = ir_frames;
                h264.set_outputRecoveryPointSEI(1);
            }

            let mut ip: nv::NV_ENC_INITIALIZE_PARAMS = zeroed();
            ip.version = nv::NV_ENC_INITIALIZE_PARAMS_VER;
            ip.encodeGUID = nv::NV_ENC_CODEC_H264_GUID;
            ip.presetGUID = preset;
            ip.encodeWidth = w; ip.encodeHeight = h; ip.darWidth = w; ip.darHeight = h;
            ip.maxEncodeWidth = w; ip.maxEncodeHeight = h;
            ip.frameRateNum = fps; ip.frameRateDen = 1;
            ip.enablePTD = 1;
            ip.enableEncodeAsync = asynch as u32;
            ip.encodeConfig = &mut cfg;
            ip.tuningInfo = tuning;
            check(f.nvEncInitializeEncoder.unwrap()(enc, &mut ip), "nvEncInitializeEncoder")?;

            let mut event = HANDLE::default();
            if asynch {
                event = CreateEventW(None, false, false, None)?;
                let mut ev: nv::NV_ENC_EVENT_PARAMS = zeroed();
                ev.version = nv::NV_ENC_EVENT_PARAMS_VER;
                ev.completionEvent = event.0;
                check(f.nvEncRegisterAsyncEvent.unwrap()(enc, &mut ev), "nvEncRegisterAsyncEvent")?;
            }

            let mut rr: nv::NV_ENC_REGISTER_RESOURCE = zeroed();
            rr.version = nv::NV_ENC_REGISTER_RESOURCE_VER;
            rr.resourceType = nv::NV_ENC_INPUT_RESOURCE_TYPE::NV_ENC_INPUT_RESOURCE_TYPE_DIRECTX;
            rr.width = w; rr.height = h; rr.pitch = 0; rr.subResourceIndex = 0;
            rr.resourceToRegister = tex.as_raw();
            rr.bufferFormat = fmt;
            rr.bufferUsage = nv::NV_ENC_BUFFER_USAGE::NV_ENC_INPUT_IMAGE;
            check(f.nvEncRegisterResource.unwrap()(enc, &mut rr), "nvEncRegisterResource")?;

            let mut cb: nv::NV_ENC_CREATE_BITSTREAM_BUFFER = zeroed();
            cb.version = nv::NV_ENC_CREATE_BITSTREAM_BUFFER_VER;
            check(f.nvEncCreateBitstreamBuffer.unwrap()(enc, &mut cb), "nvEncCreateBitstreamBuffer")?;

            let cfg = Box::new(cfg);
            let mut ip = Box::new(ip);
            ip.encodeConfig = &*cfg as *const nv::NV_ENC_CONFIG as *mut nv::NV_ENC_CONFIG;
            Ok(Self { _lib: lib, f, enc, regs: vec![(rr.registeredResource, w, h)], cur: 0, bs: cb.bitstreamBuffer, w, h, event, cfg, ip, fps, bps, ir_frames })
        }
    }

    /// Registers another input texture (a smaller ladder resolution); returns its index for `set_level`.
    fn register(&mut self, tex: &ID3D11Texture2D, w: u32, h: u32, fmt: nv::NV_ENC_BUFFER_FORMAT) -> Result<usize> {
        // SAFETY: as in `new`; the texture outlives the encoder (owned by main) and is unregistered in Drop.
        unsafe {
            let mut rr: nv::NV_ENC_REGISTER_RESOURCE = zeroed();
            rr.version = nv::NV_ENC_REGISTER_RESOURCE_VER;
            rr.resourceType = nv::NV_ENC_INPUT_RESOURCE_TYPE::NV_ENC_INPUT_RESOURCE_TYPE_DIRECTX;
            rr.width = w; rr.height = h; rr.pitch = 0; rr.subResourceIndex = 0;
            rr.resourceToRegister = tex.as_raw();
            rr.bufferFormat = fmt;
            rr.bufferUsage = nv::NV_ENC_BUFFER_USAGE::NV_ENC_INPUT_IMAGE;
            check(self.f.nvEncRegisterResource.unwrap()(self.enc, &mut rr), "nvEncRegisterResource")?;
            self.regs.push((rr.registeredResource, w, h));
        }
        Ok(self.regs.len() - 1)
    }

    /// Switches the encoded resolution (registered input `i`) and frame rate inside the same session:
    /// nvEncReconfigureEncoder with a reset and an IDR (new SPS), within maxEncodeWidth/Height (R1d-2f ladder).
    fn set_level(&mut self, i: usize, fps: u32) -> Result<()> {
        let (_, w, h) = self.regs[i];
        // SAFETY: as in set_bitrate.
        unsafe {
            self.ip.encodeWidth = w; self.ip.encodeHeight = h; self.ip.darWidth = w; self.ip.darHeight = h;
            self.ip.frameRateNum = fps;
            self.cfg.rcParams.vbvBufferSize = self.bps / fps;
            self.cfg.rcParams.vbvInitialDelay = self.bps / fps;
            let mut rp: nv::NV_ENC_RECONFIGURE_PARAMS = zeroed();
            rp.version = nv::NV_ENC_RECONFIGURE_PARAMS_VER;
            rp.reInitEncodeParams = *self.ip;
            rp.set_resetEncoder(1);
            rp.set_forceIDR(1);
            check(self.f.nvEncReconfigureEncoder.unwrap()(self.enc, &mut rp), "nvEncReconfigureEncoder (level)")?;
        }
        self.cur = i; self.w = w; self.h = h; self.fps = fps;
        Ok(())
    }

    /// Changes the CBR target without an IDR (NVENC reconfigure). VBV stays one frame long.
    fn set_bitrate(&mut self, bps: u32) -> Result<()> {
        // SAFETY: cfg and ip are the boxed structs the encoder was initialised with; ip.encodeConfig points at cfg.
        unsafe {
            self.cfg.rcParams.averageBitRate = bps;
            self.cfg.rcParams.maxBitRate = bps;
            self.cfg.rcParams.vbvBufferSize = bps / self.fps;
            self.cfg.rcParams.vbvInitialDelay = bps / self.fps;
            let mut rp: nv::NV_ENC_RECONFIGURE_PARAMS = zeroed();
            rp.version = nv::NV_ENC_RECONFIGURE_PARAMS_VER;
            rp.reInitEncodeParams = *self.ip;
            check(self.f.nvEncReconfigureEncoder.unwrap()(self.enc, &mut rp), "nvEncReconfigureEncoder")?;
        }
        self.bps = bps;
        Ok(())
    }

    /// Encodes the registered texture; returns (bytes, is_keyframe).
    /// `hard`: a real IDR even in intra-refresh mode (stream start, new viewer).
    fn encode(&mut self, idx: u32, sink: &mut Vec<u8>, force_idr: bool, hard: bool) -> Result<(usize, bool)> {
        // SAFETY: see `new`; the mapped input and locked bitstream are released before returning.
        unsafe {
            let f = &self.f;
            let mut mp: nv::NV_ENC_MAP_INPUT_RESOURCE = zeroed();
            mp.version = nv::NV_ENC_MAP_INPUT_RESOURCE_VER;
            mp.registeredResource = self.regs[self.cur].0;
            check(f.nvEncMapInputResource.unwrap()(self.enc, &mut mp), "nvEncMapInputResource")?;

            let mut pp: nv::NV_ENC_PIC_PARAMS = zeroed();
            pp.version = nv::NV_ENC_PIC_PARAMS_VER;
            pp.inputWidth = self.w; pp.inputHeight = self.h; pp.inputPitch = self.w;
            pp.inputBuffer = mp.mappedResource;
            pp.outputBitstream = self.bs;
            pp.bufferFmt = mp.mappedBufferFmt;
            pp.pictureStruct = nv::NV_ENC_PIC_STRUCT::NV_ENC_PIC_STRUCT_FRAME;
            pp.inputTimeStamp = idx as u64;
            pp.frameIdx = idx;
            pp.completionEvent = self.event.0;
            if force_idr && self.ir_frames > 0 && !hard {
                pp.codecPicParams.h264PicParams.forceIntraRefreshWithFrameCnt = self.ir_frames;
            } else if force_idr {
                pp.encodePicFlags = nv::NV_ENC_PIC_FLAGS::NV_ENC_PIC_FLAG_FORCEIDR as u32 | nv::NV_ENC_PIC_FLAGS::NV_ENC_PIC_FLAG_OUTPUT_SPSPPS as u32;
            }
            let st = f.nvEncEncodePicture.unwrap()(self.enc, &mut pp);
            let res = (|| {
                check(st, "nvEncEncodePicture")?;
                if !self.event.is_invalid() && !self.event.0.is_null() {
                    if WaitForSingleObject(self.event, 2000) != WAIT_OBJECT_0 { bail!("NVENC completion event timed out"); }
                }
                let mut lb: nv::NV_ENC_LOCK_BITSTREAM = zeroed();
                lb.version = nv::NV_ENC_LOCK_BITSTREAM_VER;
                lb.outputBitstream = self.bs;
                check(f.nvEncLockBitstream.unwrap()(self.enc, &mut lb), "nvEncLockBitstream")?;
                let n = lb.bitstreamSizeInBytes as usize;
                sink.extend_from_slice(std::slice::from_raw_parts(lb.bitstreamBufferPtr as *const u8, n));
                let key = matches!(lb.pictureType, nv::NV_ENC_PIC_TYPE::NV_ENC_PIC_TYPE_IDR | nv::NV_ENC_PIC_TYPE::NV_ENC_PIC_TYPE_I);
                check(f.nvEncUnlockBitstream.unwrap()(self.enc, self.bs), "nvEncUnlockBitstream")?;
                Ok((n, key))
            })();
            f.nvEncUnmapInputResource.unwrap()(self.enc, mp.mappedResource);
            res
        }
    }
}

impl Drop for Nvenc {
    fn drop(&mut self) {
        // SAFETY: handles were created by this session and are released once.
        unsafe {
            let f = &self.f;
            f.nvEncDestroyBitstreamBuffer.unwrap()(self.enc, self.bs);
            for (r, _, _) in &self.regs { f.nvEncUnregisterResource.unwrap()(self.enc, *r); }
            if !self.event.0.is_null() {
                let mut ev: nv::NV_ENC_EVENT_PARAMS = zeroed();
                ev.version = nv::NV_ENC_EVENT_PARAMS_VER;
                ev.completionEvent = self.event.0;
                f.nvEncUnregisterAsyncEvent.unwrap()(self.enc, &mut ev);
            }
            f.nvEncDestroyEncoder.unwrap()(self.enc);
            if !self.event.0.is_null() { let _ = CloseHandle(self.event); }
        }
    }
}

/// BGRA desktop texture -> NV12 texture on the GPU with the D3D11 video processor
/// (BT.709 limited range). Reads the duplicated texture directly, so no CopyResource.
struct Nv12 {
    vdev: ID3D11VideoDevice,
    vctx: ID3D11VideoContext,
    venum: ID3D11VideoProcessorEnumerator,
    vp: ID3D11VideoProcessor,
    out: ID3D11VideoProcessorOutputView,
    /// Input views keyed by the duplicated texture (DXGI usually hands back the same one).
    views: Vec<(usize, ID3D11VideoProcessorInputView)>,
}

impl Nv12 {
    fn new(device: &ID3D11Device, ctx: &ID3D11DeviceContext, nv12: &ID3D11Texture2D, w: u32, h: u32, ow: u32, oh: u32, fps: u32) -> Result<Self> {
        // SAFETY: D3D11 video API with fully initialised descriptors.
        unsafe {
            let vdev: ID3D11VideoDevice = device.cast()?;
            let vctx: ID3D11VideoContext = ctx.cast()?;
            let rate = DXGI_RATIONAL { Numerator: fps, Denominator: 1 };
            let cd = D3D11_VIDEO_PROCESSOR_CONTENT_DESC {
                InputFrameFormat: D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE, InputFrameRate: rate, InputWidth: w, InputHeight: h,
                OutputFrameRate: rate, OutputWidth: ow, OutputHeight: oh, Usage: D3D11_VIDEO_USAGE_OPTIMAL_SPEED,
            };
            let venum = vdev.CreateVideoProcessorEnumerator(&cd)?;
            let vp = vdev.CreateVideoProcessor(&venum, 0)?;
            let mut od = D3D11_VIDEO_PROCESSOR_OUTPUT_VIEW_DESC { ViewDimension: D3D11_VPOV_DIMENSION_TEXTURE2D, ..Default::default() };
            od.Anonymous.Texture2D.MipSlice = 0;
            let mut out = None;
            vdev.CreateVideoProcessorOutputView(nv12, &venum, &od, Some(&mut out))?;
            if let Ok(v1) = vctx.cast::<ID3D11VideoContext1>() {
                v1.VideoProcessorSetStreamColorSpace1(&vp, 0, DXGI_COLOR_SPACE_RGB_FULL_G22_NONE_P709);
                v1.VideoProcessorSetOutputColorSpace1(&vp, DXGI_COLOR_SPACE_YCBCR_STUDIO_G22_LEFT_P709);
            }
            vctx.VideoProcessorSetStreamFrameFormat(&vp, 0, D3D11_VIDEO_FRAME_FORMAT_PROGRESSIVE);
            vctx.VideoProcessorSetStreamAutoProcessingMode(&vp, 0, false);
            Ok(Self { vdev, vctx, venum, vp, out: out.unwrap(), views: Vec::new() })
        }
    }

    fn convert(&mut self, src: &ID3D11Texture2D) -> Result<()> {
        // SAFETY: views reference live textures; the stream struct's ManuallyDrop view is
        // dropped explicitly after the blit.
        unsafe {
            let key = src.as_raw() as usize;
            let view = match self.views.iter().find(|(k, _)| *k == key) {
                Some((_, v)) => v.clone(),
                None => {
                    let mut d = D3D11_VIDEO_PROCESSOR_INPUT_VIEW_DESC { FourCC: 0, ViewDimension: D3D11_VPIV_DIMENSION_TEXTURE2D, ..Default::default() };
                    d.Anonymous.Texture2D.MipSlice = 0;
                    let mut v = None;
                    self.vdev.CreateVideoProcessorInputView(src, &self.venum, &d, Some(&mut v))?;
                    let v = v.unwrap();
                    if self.views.len() > 8 { self.views.clear(); }
                    self.views.push((key, v.clone()));
                    v
                }
            };
            let mut stream = D3D11_VIDEO_PROCESSOR_STREAM { Enable: true.into(), ..Default::default() };
            stream.pInputSurface = std::mem::ManuallyDrop::new(Some(view));
            let r = self.vctx.VideoProcessorBlt(&self.vp, &self.out, 0, std::slice::from_ref(&stream));
            std::mem::ManuallyDrop::drop(&mut stream.pInputSurface);
            r?;
            Ok(())
        }
    }
}

#[derive(Default)]
struct Series(Vec<f64>);
impl Series {
    fn push(&mut self, v: f64) { self.0.push(v) }
    fn pct(&self, p: f64) -> f64 {
        if self.0.is_empty() { return f64::NAN; }
        let mut v = self.0.clone();
        v.sort_by(|a, b| a.partial_cmp(b).unwrap());
        v[((v.len() - 1) as f64 * p).round() as usize]
    }
    fn line(&self, name: &str) -> String {
        format!("{name:<20} n={:<5} p50={:>6.2} ms  p95={:>6.2} ms  p99={:>6.2} ms  max={:>6.2} ms",
            self.0.len(), self.pct(0.5), self.pct(0.95), self.pct(0.99), self.pct(1.0))
    }
}

/// `--agent-ipc` (docs/remote-desktop/10 §7): the Pygg Sync agent starts this helper for one session.
/// stdout carries only the IPC lines (the bench's own logs go to stderr); stdin closing or
/// `{"stop":{}}` ends the process.
mod ipc {
    use anyhow::{anyhow, Context, Result};
    use std::io::{BufRead, Write};
    use std::sync::Mutex;
    static OUT: Mutex<Option<std::fs::File>> = Mutex::new(None);
    pub struct Open { pub session_ms: u64, pub offer: String, pub turn: Option<crate::webrtc::Turn>, pub prepared: Option<crate::webrtc::Prepared> }
    /// Ends the process after the session thread had a moment to close and free its TURN allocation.
    pub fn end(reason: &str) -> ! {
        crate::webrtc::STOP.store(true, std::sync::atomic::Ordering::Relaxed);
        std::thread::sleep(std::time::Duration::from_millis(300));
        write(&format!("{{\"state\":\"closed\",\"reason\":\"{reason}\"}}"));
        std::process::exit(0);
    }
    pub fn write(line: &str) {
        if let Ok(mut g) = OUT.lock() { if let Some(f) = g.as_mut() { let _ = f.write_all(format!("{line}
").as_bytes()); let _ = f.flush(); } }
    }
    /// Takes stdout for IPC and points the standard output handle at stderr.
    fn take_stdout() -> Result<()> {
        use std::os::windows::io::FromRawHandle;
        use windows::Win32::System::Console::{GetStdHandle, SetStdHandle, STD_ERROR_HANDLE, STD_OUTPUT_HANDLE};
        // SAFETY: the process's own standard handles; ownership of the stdout handle moves to `OUT`.
        unsafe {
            let out = GetStdHandle(STD_OUTPUT_HANDLE)?;
            let err = GetStdHandle(STD_ERROR_HANDLE)?;
            SetStdHandle(STD_OUTPUT_HANDLE, err)?;
            *OUT.lock().map_err(|_| anyhow!("ipc"))? = Some(std::fs::File::from_raw_handle(out.0 as _));
        }
        Ok(())
    }
    /// TURN over UDP only for now (R1d-3a step 4 adds TCP/TLS).
    fn parse_turn(t: &serde_json::Value) -> Option<crate::webrtc::Turn> {
        if t.is_null() { return None; }
        let server = t["urls"].as_array()?.iter().filter_map(|u| u.as_str()).find_map(|u| {
            let rest = u.strip_prefix("turn:")?;
            let (hostport, query) = rest.split_once('?').unwrap_or((rest, ""));
            (query.is_empty() || query == "transport=udp").then(|| hostport.to_string())
        })?;
        Some(crate::webrtc::Turn { server, user: t["username"].as_str()?.to_string(), pass: t["password"].as_str()?.to_string() })
    }
    fn parse(line: &str) -> Result<serde_json::Value> {
        if line.len() > 64 * 1024 { anyhow::bail!("message too large"); }
        serde_json::from_str(line).context("ipc message")
    }
    /// Messages: optionally `{"prepare":{turn}}` first (a warm helper: sockets, STUN and TURN done
    /// before any offer, answered with `{"ready":...}`), then `{"open":{sessionId, perm, offer, turn,
    /// sessionMs}}`. stdin closing at any point ends the process cleanly.
    pub fn begin(started: std::time::Instant) -> Result<Open> {
        take_stdout()?;
        let (ltx, lrx) = std::sync::mpsc::channel::<String>();
        std::thread::spawn(move || {
            for l in std::io::stdin().lock().lines() { match l { Ok(l) => if ltx.send(l).is_err() { break }, Err(_) => break } }
        });
        let mut msg = parse(&lrx.recv().context("no message")?)?;
        let mut prepared = None;
        if let Some(p) = msg.get("prepare") {
            let mut pr = crate::webrtc::prepare(std::net::IpAddr::from([0u8, 0, 0, 0]), parse_turn(&p["turn"]).as_ref())?;
            write(&serde_json::json!({"ready":{"gatherMs":pr.gather_ms() as u64,"relay":pr.has_relay(),"startMs":started.elapsed().as_millis() as u64}}).to_string());
            let line = loop {
                match lrx.try_recv() {
                    Ok(l) => break l,
                    Err(std::sync::mpsc::TryRecvError::Empty) => pr.idle(std::time::Duration::from_millis(50)),
                    // The agent let this warm helper go: drop the transport (deletes the allocation) and leave.
                    Err(std::sync::mpsc::TryRecvError::Disconnected) => { drop(pr); std::process::exit(0); }
                }
            };
            prepared = Some(pr);
            msg = parse(&line)?;
        }
        let o = msg.get("open").ok_or_else(|| anyhow!("expected open"))?;
        let offer = o["offer"].as_str().ok_or_else(|| anyhow!("offer"))?.to_string();
        let session_ms = o["sessionMs"].as_u64().unwrap_or(3_600_000).min(3_600_000);
        // The agent decided the permission from the PC's grant; anything else is refused (fail closed).
        match o["perm"].as_str() {
            Some("view") => crate::input::CONTROL.store(false, std::sync::atomic::Ordering::Relaxed),
            Some("control") => crate::input::CONTROL.store(true, std::sync::atomic::Ordering::Relaxed),
            _ => anyhow::bail!("unknown permission"),
        }
        let turn = if prepared.is_some() { None } else { parse_turn(&o["turn"]) };
        // Stop when the agent says so or goes away.
        std::thread::spawn(move || {
            for l in lrx { if l.contains("\"stop\"") { break; } }
            end("stopped");
        });
        // Session events from the WebRTC thread; the process ends with the session.
        let (tx, rx) = std::sync::mpsc::sync_channel::<String>(16);
        let _ = crate::webrtc::EVENTS.set(tx);
        std::thread::spawn(move || {
            for e in rx { write(&e); if e.contains("\"closed\"") { std::process::exit(0); } }
        });
        Ok(Open { session_ms, offer, turn, prepared })
    }
}

/// The last image should go out again: the viewer needs a keyframe, or nothing went out for a second.
fn repeat_due(rtc: &Option<webrtc::Handle>, last_encode: Option<Instant>) -> bool {
    use std::sync::atomic::Ordering::Relaxed;
    rtc.as_ref().is_some_and(|r| r.ready.load(Relaxed)
        && (r.need_idr.load(Relaxed) || r.want_idr.load(Relaxed) || last_encode.is_none_or(|t| t.elapsed() >= std::time::Duration::from_secs(1))))
}

/// One display the phone can show.
#[derive(Clone, Debug)]
struct Display { adapter: u32, output: u32, rect: (i32, i32, i32, i32), primary: bool }

/// Every output attached to the desktop, on every adapter.
fn enumerate_displays() -> Result<Vec<Display>> {
    let mut out = Vec::new();
    // SAFETY: plain DXGI enumeration; COM objects are reference counted by the `windows` crate.
    unsafe {
        let factory: IDXGIFactory1 = CreateDXGIFactory1()?;
        let mut ai = 0;
        while let Ok(adapter) = factory.EnumAdapters1(ai) {
            let mut oi = 0;
            while let Ok(o) = adapter.EnumOutputs(oi) {
                if let Ok(d) = o.GetDesc() {
                    if d.AttachedToDesktop.as_bool() {
                        let r = d.DesktopCoordinates;
                        out.push(Display { adapter: ai, output: oi, rect: (r.left, r.top, r.right, r.bottom), primary: r.left == 0 && r.top == 0 });
                    }
                }
                oi += 1;
            }
            ai += 1;
        }
    }
    if out.is_empty() { bail!("no display attached to the desktop"); }
    Ok(out)
}

/// The list for the phone (message 130): index, size, place on the desktop, primary, and which is shown.
fn publish_displays(list: &[Display], current: usize) {
    let v = serde_json::json!({
        "current": current,
        "displays": list.iter().enumerate().map(|(i, d)| serde_json::json!({
            "i": i, "w": d.rect.2 - d.rect.0, "h": d.rect.3 - d.rect.1, "x": d.rect.0, "y": d.rect.1, "primary": d.primary,
        })).collect::<Vec<_>>(),
    });
    *webrtc::DISPLAYS.lock().unwrap() = v.to_string();
    webrtc::DISPLAYS_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
}

fn main() -> Result<()> {
    let started = Instant::now();
    let agent = std::env::args().nth(1).as_deref() == Some("--agent-ipc");
    if !agent && !cfg!(feature = "bench") { bail!("pygg-sync-desk is started by the Pygg Sync agent (--agent-ipc)"); }
    // Physical pixels everywhere (display rectangles, pointer, SendInput), whatever each display's scaling.
    // SAFETY: process-wide setting made before any window or display API is used.
    if std::env::var_os("DESK_NO_DPI").is_none() { unsafe { let _ = windows::Win32::UI::HiDpi::SetProcessDpiAwarenessContext(windows::Win32::UI::HiDpi::DPI_AWARENESS_CONTEXT_PER_MONITOR_AWARE_V2); } }
    let ipc = if agent {
        match ipc::begin(started) {
            Ok(o) => Some(o),
            Err(e) => { ipc::write(r#"{"error":"bad_open"}"#); return Err(e); }
        }
    } else { None };
    let a = if let Some(o) = &ipc {
        // One session: screen (or DESK_SYNTHETIC=1 in development), quality ladder, all interfaces.
        Args { seconds: o.session_ms / 1000, mbps: 4, fps: 60, out: None, adapter: 0, output: 0, input: Input::Argb, preset: 1, tuning: "ull".into(),
            asynch: false, label: "agent".into(), serve: None, connect: None, webrtc: Some(0), host_ip: Some(std::net::IpAddr::from([0u8, 0, 0, 0])),
            peer_ip: None, synthetic: std::env::var_os("DESK_SYNTHETIC").is_some(), adaptive: true }
    } else { args()? };
    // Answer the agent before setting up capture and the encoder: they take a while and can run
    // while ICE and DTLS complete (the session waits for frames).
    let mut ipc = ipc;
    let early = match ipc.take() {
        Some(o) => {
            let h = webrtc::Handle::for_agent();
            match h.accept(&o.offer, a.host_ip.unwrap_or(std::net::IpAddr::from([0u8, 0, 0, 0])), a.mbps as u64, o.turn, o.prepared) {
                Ok(answer) => {
                    let mut timing = serde_json::Map::new();
                    for (k, v) in webrtc::TIMING.lock().map(|t| t.clone()).unwrap_or_default() { timing.insert(k.into(), serde_json::json!(v as u64)); }
                    timing.insert("helperMs".into(), serde_json::json!(started.elapsed().as_millis() as u64));
                    ipc::write(&serde_json::json!({ "answer": answer, "timing": timing }).to_string())
                }
                Err(e) => { ipc::write(r#"{"error":"offer"}"#); return Err(e); }
            }
            Some(h)
        }
        None => None,
    };
    // DESK_LOG=str0m=debug,... turns on str0m's internal logs (R1d BWE diagnosis), written to stderr.
    if let Ok(filter) = std::env::var("DESK_LOG") {
        tracing_subscriber::fmt().with_env_filter(tracing_subscriber::EnvFilter::new(filter)).with_writer(std::io::stderr).init();
    }
    let mut freq = 0i64;
    // SAFETY: out-parameter only.
    unsafe { QueryPerformanceFrequency(&mut freq)? };
    let ms = |ticks: i64| ticks as f64 * 1000.0 / freq as f64;

    // Displays (docs/remote-desktop/14): every output of every adapter, in desktop order. The phone gets
    // the list on its `ctl` channel and may pick another one; the capture pipeline is then rebuilt.
    let mut displays = enumerate_displays()?;
    publish_displays(&displays, 0);
    let mut current = if agent {
        displays.iter().position(|d| d.primary).unwrap_or(0)
    } else {
        displays.iter().position(|d| d.adapter == a.adapter && d.output == a.output).unwrap_or(0)
    };
    // --serve PORT: wait for one viewer (R1c test app), then send each frame as
    // [u32 len][u32 index][f32 PC present->bitstream ms][H.264 access unit], little-endian.
    // --webrtc PORT --host-ip IP: str0m WebRTC host for a browser viewer (R1d-1).
    let rtc = match (early, a.webrtc) {
        (Some(h), _) => Some(h),
        #[cfg(feature = "bench")]
        (None, Some(port)) => Some(webrtc::start(port, a.host_ip.ok_or_else(|| anyhow!("--webrtc needs --host-ip (the PC's LAN address)"))?, a.mbps as u64, a.peer_ip)?),
        _ => None,
    };
    let session_start = Instant::now();
    let mut waited = false;
    let mut lost = 0u32;
    let mut secure_seq = 0u64;
    let mut dup_failures = 0u32;
    let mut secure_size_logged = false;
    unlock::NV12.store(a.input == Input::Nv12, std::sync::atomic::Ordering::SeqCst);
    unlock::start();
    let mut resume_input_at: Option<Instant> = None;
    'outer: loop {
    // Displays may have moved, changed size or gone (round 12, item 8): read them again on every rebuild.
    if let Ok(d) = enumerate_displays() { displays = d; }
    if current >= displays.len() { current = displays.iter().position(|d| d.primary).unwrap_or(0); }
    let shown = displays.get(current).cloned().ok_or_else(|| anyhow!("no display"))?;
    publish_displays(&displays, current);
    *input::DISPLAY_RECT.lock().unwrap() = shown.rect;
    // SAFETY: plain DXGI/D3D11 setup; COM objects are reference counted by the `windows` crate.
    let (device, ctx, dupl, w, h, name) = unsafe {
        let factory: IDXGIFactory1 = CreateDXGIFactory1()?;
        let adapter = factory.EnumAdapters1(shown.adapter)?;
        let output = adapter.EnumOutputs(shown.output)?;
        let output1: IDXGIOutput1 = output.cast()?;
        let mut device = None;
        let mut ctx = None;
        D3D11CreateDevice(&adapter, D3D_DRIVER_TYPE_UNKNOWN, HMODULE::default(), D3D11_CREATE_DEVICE_BGRA_SUPPORT,
            None, D3D11_SDK_VERSION, Some(&mut device), None, Some(&mut ctx))?;
        let device = device.unwrap();
        // On the lock screen's PIN box (or a UAC prompt) duplication is refused to this process: the
        // session goes on without it (the unlock broker may supply the picture, docs/remote-desktop/17).
        let dupl = match output1.DuplicateOutput(&device) {
            Ok(d) => Some(d),
            Err(e) if unlock::active() || lockstate::current() != lockstate::USABLE => { println!("capture: no duplication while locked or secure ({e})"); None }
            // A desktop switch can refuse it for a moment even on a usable PC: retry for a while.
            Err(e) if dup_failures < 20 => { dup_failures += 1; println!("capture: DuplicateOutput failed ({e}), retrying"); std::thread::sleep(std::time::Duration::from_millis(500)); None }
            Err(e) => return Err(anyhow::Error::from(e).context("DuplicateOutput (another app may own it, or the desktop is secure)")),
        };
        let (dw, dh) = match &dupl {
            Some(d) => { dup_failures = 0; let d = d.GetDesc(); (d.ModeDesc.Width, d.ModeDesc.Height) }
            None => ((shown.rect.2 - shown.rect.0).max(2) as u32, (shown.rect.3 - shown.rect.1).max(2) as u32),
        };
        let ad = adapter.GetDesc1()?;
        let name = String::from_utf16_lossy(&ad.Description).trim_end_matches('\0').to_string();
        (device, ctx.unwrap(), dupl, dw, dh, name)
    };
    let nv12 = a.input == Input::Nv12;
    println!("adapter: {name}  output {}: {w}x{h}  target {} fps, {} Mbps CBR, H.264 High, P{} tuning {}, {} input, {} mode, no B, infinite GOP",
        a.output, a.fps, a.mbps, a.preset, a.tuning, if nv12 { "NV12 (video processor)" } else { "ARGB (NVENC converts)" },
        if a.asynch { "async" } else { "sync" });

    // SAFETY: texture description is fully initialised.
    let tex = unsafe {
        let desc = D3D11_TEXTURE2D_DESC {
            Width: w, Height: h, MipLevels: 1, ArraySize: 1,
            Format: if nv12 { DXGI_FORMAT_NV12 } else { DXGI_FORMAT_B8G8R8A8_UNORM },
            SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 }, Usage: D3D11_USAGE_DEFAULT,
            BindFlags: D3D11_BIND_RENDER_TARGET.0 as u32, CPUAccessFlags: 0, MiscFlags: 0,
        };
        let mut t = None;
        device.CreateTexture2D(&desc, None, Some(&mut t))?;
        t.unwrap()
    };
    let fmt = if nv12 { nv::NV_ENC_BUFFER_FORMAT::NV_ENC_BUFFER_FORMAT_NV12 } else { nv::NV_ENC_BUFFER_FORMAT::NV_ENC_BUFFER_FORMAT_ARGB };
    let mut conv = if nv12 { Some(Nv12::new(&device, &ctx, &tex, w, h, w, h, a.fps)?) } else { None };
    // --adaptive (R1d-2f): quality ladder. Captured BGRA frames are downscaled on the GPU (video processor) into one
    // NV12 texture per resolution; NVENC switches resolution/fps in the same session when the bandwidth changes.
    if a.adaptive && (nv12 || a.webrtc.is_none()) { bail!("--adaptive needs --input argb and --webrtc"); }
    let mut ladder = if a.adaptive { Some(Ladder::new(w, h, a.fps)) } else { None };
    let mut level_tex: Vec<(ID3D11Texture2D, Nv12)> = Vec::new();
    if let Some(l) = &ladder {
        for &(lw, lh) in &l.sizes {
            // SAFETY: texture description is fully initialised.
            let t = unsafe {
                let desc = D3D11_TEXTURE2D_DESC {
                    Width: lw, Height: lh, MipLevels: 1, ArraySize: 1, Format: DXGI_FORMAT_NV12,
                    SampleDesc: DXGI_SAMPLE_DESC { Count: 1, Quality: 0 }, Usage: D3D11_USAGE_DEFAULT,
                    BindFlags: D3D11_BIND_RENDER_TARGET.0 as u32, CPUAccessFlags: 0, MiscFlags: 0,
                };
                let mut t = None;
                device.CreateTexture2D(&desc, None, Some(&mut t))?;
                t.unwrap()
            };
            let c = Nv12::new(&device, &ctx, &t, w, h, lw, lh, a.fps)?;
            level_tex.push((t, c));
        }
    }
    let mut enc = match level_tex.first() {
        Some((t, _)) => Nvenc::new(&device, t, w, h, a.fps, a.mbps, nv::NV_ENC_BUFFER_FORMAT::NV_ENC_BUFFER_FORMAT_NV12, preset_guid(a.preset)?, tuning(&a.tuning)?, a.asynch)?,
        None => Nvenc::new(&device, &tex, w, h, a.fps, a.mbps, fmt, preset_guid(a.preset)?, tuning(&a.tuning)?, a.asynch)?,
    };
    for (i, (t, _)) in level_tex.iter().enumerate().skip(1) {
        let (lw, lh) = ladder.as_ref().unwrap().sizes[i];
        enc.register(t, lw, lh, nv::NV_ENC_BUFFER_FORMAT::NV_ENC_BUFFER_FORMAT_NV12)?;
    }
    let mut last_encode: Option<Instant> = None;
    let mut skipped_fps = 0u32;
    let mut force_level_idr = false;

    let (mut cap, mut copy, mut encode, mut total) = (Series::default(), Series::default(), Series::default(), Series::default());
    let mut sizes = Series::default();
    let (mut frames, mut keyframes, mut skipped_presents, mut pointer_only, mut timeouts) = (0u32, 0u32, 0u64, 0u32, 0u32);
    let mut bytes = 0usize;
    let mut sink = Vec::new();
    let mut file = match &a.out { Some(p) => Some(std::fs::File::create(p)?), None => None };
    if let Some(r) = rtc.as_ref().filter(|_| !std::mem::replace(&mut waited, true)) {
        println!("waiting for the viewer to connect...");
        let t0 = Instant::now();
        while !r.ready.load(std::sync::atomic::Ordering::Relaxed) {
            // The agent's helper gives up when ICE/DTLS does not finish in time.
            if agent && t0.elapsed() > std::time::Duration::from_secs(30) {
                ipc::end("connect_timeout");
            }
            std::thread::sleep(std::time::Duration::from_millis(50));
        }
        println!("viewer ready");
    }
    let mut viewer = match (&a.connect, a.serve) {
        // --connect HOST:PORT: dial out to a viewer that listens (no inbound firewall rule needed on the PC).
        (Some(addr), _) => {
            let c = std::net::TcpStream::connect(addr.as_str())?;
            c.set_nodelay(true)?;
            println!("connected to viewer {addr}");
            Some(c)
        }
        (None, serve) => match serve {
        Some(port) => {
            let l = std::net::TcpListener::bind(("127.0.0.1", port))?;
            println!("waiting for a viewer on port {port}...");
            let (c, peer) = l.accept()?;
            c.set_nodelay(true)?;
            println!("viewer connected from {peer}");
            Some(c)
        }
        None => None,
        },
    };
    if a.synthetic && a.input == Input::Nv12 { bail!("--synthetic draws BGRA: use --input argb"); }
    let (mut synth_idx, mut synth_rng, mut synth_buf) = (0u64, 0x9e37_79b9u32, vec![0u32; 640 * 360]);
    let mut clock_buf = vec![0xff00_0000u32; (CLOCK_W * CLOCK_H) as usize];
    // IDR control (Codex R1d-2c review): coalesce keyframe requests and keep at least DESK_IDR_MIN_MS
    // (default 150) between IDRs; a request that arrives sooner stays pending instead of being lost.
    let idr_min = std::time::Duration::from_millis(std::env::var("DESK_IDR_MIN_MS").ok().and_then(|v| v.parse().ok()).unwrap_or(150));
    // With intra refresh, do not start a new refresh before the current one has covered the picture.
    let idr_min = idr_min.max(std::time::Duration::from_millis(ir_settings().0 as u64 * 1000 / a.fps.max(1) as u64));
    if ir_settings().0 > 0 { println!("recovery: intra refresh over {} frames, at most one per {} ms", ir_settings().0, idr_min.as_millis()); }
    let mut last_idr: Option<Instant> = None;
    let mut idr_count = 0u32;
    let env_ms = |k: &str, d: u64| std::env::var(k).ok().and_then(|v| v.parse().ok()).unwrap_or(d);
    let (backlog_hi, backlog_lo) = (env_ms("DESK_BACKLOG_HI", 50), env_ms("DESK_BACKLOG_LO", 20));
    let mut paused = false;
    let mut skipped_backlog = 0u32;
    let mut backlog_skips_total = 0u64;
    let mut last_idr_log = Instant::now();
    let start = Instant::now();
    let mut last_progress = Instant::now();
    while session_start.elapsed().as_secs() < a.seconds {
        if resume_input_at.is_some_and(|t| Instant::now() >= t) {
            input::PAUSED.store(false, std::sync::atomic::Ordering::Relaxed);
            resume_input_at = None;
        }
        if last_progress.elapsed().as_secs() >= 2 {
            println!("capture: frames {frames} idle timeouts {timeouts} pointer-only {pointer_only} on display {current} | input applied {} refused {}",
                input::APPLIED.load(std::sync::atomic::Ordering::Relaxed), input::REFUSED.load(std::sync::atomic::Ordering::Relaxed));
            last_progress = Instant::now();
        }
        // The unlock broker captures the primary display only: show that one while it serves the lock screen.
        if unlock::active() && !displays.get(current).is_some_and(|d| d.primary) {
            if let Some(p) = displays.iter().position(|d| d.primary) {
                println!("display: unlocking shows the primary display ({p})");
                current = p;
                if let Some(r) = &rtc { r.need_idr.store(true, std::sync::atomic::Ordering::Relaxed); }
                continue 'outer;
            }
        }
        // The phone picked another display: rebuild capture and encoder for it (the session goes on).
        let req = webrtc::DISPLAY_REQUEST.swap(-1, std::sync::atomic::Ordering::Relaxed);
        if req >= 0 && (req as usize) < displays.len() && req as usize != current {
            println!("display: switching to {req}");
            // The phone may still show the old display: pointer input waits for the new one (round 12, item 4).
            input::PAUSED.store(true, std::sync::atomic::Ordering::Relaxed);
            resume_input_at = None;
            input::release_all();
            current = req as usize;
            if let Some(r) = &rtc { r.need_idr.store(true, std::sync::atomic::Ordering::Relaxed); }
            continue 'outer;
        }
        let (present, t_acq) = if a.synthetic {
            // --synthetic: a 640x360 noise box moving over a static background at a.fps, drawn on the GPU
            // texture directly (no desktop capture: works with the screen off and never shows private content).
            let due = start + std::time::Duration::from_secs_f64(synth_idx as f64 / a.fps as f64);
            if let Some(w) = due.checked_duration_since(Instant::now()) { std::thread::sleep(w); }
            synth_idx += 1;
            let (bw, bh) = (640u32, 360u32);
            for px in synth_buf.iter_mut() { synth_rng ^= synth_rng << 13; synth_rng ^= synth_rng >> 17; synth_rng ^= synth_rng << 5; *px = synth_rng | 0xff00_0000; }
            let x = ((synth_idx * 7) % (w - bw) as u64) as u32;
            let y = 200 + ((synth_idx * 3) % (h - bh - 200) as u64) as u32; // keep clear of the clock
            let bx = D3D11_BOX { left: x, top: y, front: 0, right: x + bw, bottom: y + bh, back: 1 };
            let t = qpc();
            // PC wall-clock ms (last 6 digits) as 7-segment digits, so the R1e overlay method works on synthetic frames.
            let wall = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_millis() as u64 % 1_000_000).unwrap_or(0);
            draw_clock(&mut clock_buf, wall);
            let cb = D3D11_BOX { left: 40, top: 40, right: 40 + CLOCK_W, bottom: 40 + CLOCK_H, front: 0, back: 1 };
            // SAFETY: the boxes lie inside the texture and the buffers hold the stated pixel counts.
            unsafe {
                ctx.UpdateSubresource(&tex, 0, Some(&bx), synth_buf.as_ptr() as *const c_void, bw * 4, 0);
                ctx.UpdateSubresource(&tex, 0, Some(&cb), clock_buf.as_ptr() as *const c_void, CLOCK_W * 4, 0);
                ctx.Flush();
            }
            (t, t)
        } else if (unlock::active() || dupl.is_none()) && !nv12 {
            // Locked PC: the unlock broker's frames (BGRA, the primary display's size), or nothing.
            let seq = unlock::FRAME_SEQ.load(std::sync::atomic::Ordering::SeqCst);
            let mut uploaded = false;
            if unlock::active() && seq != secure_seq {
                secure_seq = seq;
                if let Some((fw, fh, px)) = unlock::LATEST.lock().unwrap().as_ref() {
                    if *fw == w && *fh == h {
                        // SAFETY: the buffer holds w * h BGRA pixels, the texture's own size and format.
                        unsafe { ctx.UpdateSubresource(&tex, 0, None, px.as_ptr() as *const c_void, w * 4, 0); ctx.Flush(); }
                        uploaded = true;
                    } else if !secure_size_logged {
                        secure_size_logged = true;
                        println!("unlock: frame {fw}x{fh} does not match the shown display {w}x{h}");
                    }
                }
            }
            if !uploaded {
                // Own capture can come back once the PC is usable again.
                if dupl.is_none() && !unlock::active() && lockstate::current() == lockstate::USABLE { continue 'outer; }
                if !repeat_due(&rtc, last_encode) { std::thread::sleep(std::time::Duration::from_millis(30)); continue; }
            }
            let t = qpc();
            (t, t)
        } else if dupl.is_none() {
            std::thread::sleep(std::time::Duration::from_millis(500));
            continue 'outer;
        } else {
            let dupl = dupl.as_ref().unwrap();
            let mut info = DXGI_OUTDUPL_FRAME_INFO::default();
            let mut res: Option<IDXGIResource> = None;
            // SAFETY: frame is released on every path below before the next acquire.
            let got = unsafe { dupl.AcquireNextFrame(100, &mut info, &mut res) };
            // Nothing changed on the screen: encode the last image again when the viewer needs a
            // keyframe (it just connected, or lost data) or nothing went out for a second. A static or
            // idle screen otherwise sends nothing at all, and a lost frame is never repaired.
            let repeat = match &got {
                Err(e) if e.code() == DXGI_ERROR_WAIT_TIMEOUT => {
                    timeouts += 1;
                    if !repeat_due(&rtc, last_encode) { continue; }
                    true
                }
                _ => false,
            };
            if repeat {
                let t = qpc();
                (t, t)
            } else {
            match got {
                Ok(()) => {}
                Err(e) if e.code() == DXGI_ERROR_WAIT_TIMEOUT => continue,
                Err(e) if e.code() == DXGI_ERROR_ACCESS_LOST => {
                    // Locking the PC takes duplication away; only count losses on a usable PC.
                    if lockstate::current() == lockstate::USABLE { lost += 1; }
                    if lost > 50 { bail!("desktop duplication lost too often (UAC or lock screen?)"); }
                    std::thread::sleep(std::time::Duration::from_millis(200));
                    continue 'outer;
                }
                Err(e) => return Err(e.into()),
            }
            let t_acq = qpc();
            if info.LastMouseUpdateTime != 0 {
                let p = info.PointerPosition;
                let nx = (p.Position.x.clamp(0, w as i32 - 1) as u64 * 65535 / (w.max(2) as u64 - 1)) as u16;
                let ny = (p.Position.y.clamp(0, h as i32 - 1) as u64 * 65535 / (h.max(2) as u64 - 1)) as u16;
                let mut c = webrtc::CURSOR.lock().unwrap();
                *c = (nx, ny, p.Visible.as_bool(), c.3 + 1);
                drop(c);
                // A new pointer shape comes with this frame: read it before ReleaseFrame.
                if info.PointerShapeBufferSize > 0 && info.PointerShapeBufferSize <= 1 << 20 {
                    let mut buf = vec![0u8; info.PointerShapeBufferSize as usize];
                    let (mut need, mut si) = (0u32, DXGI_OUTDUPL_POINTER_SHAPE_INFO::default());
                    // SAFETY: the buffer holds the size DXGI asked for; the frame is still acquired.
                    let got = unsafe { dupl.GetFramePointerShape(buf.len() as u32, buf.as_mut_ptr() as *mut c_void, &mut need, &mut si) };
                    if got.is_ok() {
                        if let Some(shape) = cursor::convert(si.Type, si.Width, si.Height, si.Pitch, (si.HotSpot.x, si.HotSpot.y), &buf) {
                            let mut g = webrtc::CURSOR_SHAPE.lock().unwrap();
                            g.1 += 1;
                            g.0 = Some(shape);
                        }
                    }
                }
            }
            if info.LastPresentTime == 0 {
                pointer_only += 1;
                // SAFETY: matching release for the acquire above.
                unsafe { dupl.ReleaseFrame()? };
                // Only the pointer moved: still send the last image when a keyframe or a refresh is due
                // (round 12, item 7), or a moving mouse would hold back recovery on a static screen.
                if !repeat_due(&rtc, last_encode) { continue; }
                let t = qpc();
                (t, t)
            } else {
            if info.AccumulatedFrames > 1 { skipped_presents += (info.AccumulatedFrames - 1) as u64; }
            // SAFETY: the acquired texture is valid until ReleaseFrame.
            unsafe {
                let src: ID3D11Texture2D = res.unwrap().cast()?;
                match conv.as_mut() {
                    Some(c) => c.convert(&src)?,
                    None => ctx.CopyResource(&tex, &src),
                }
                ctx.Flush();
                dupl.ReleaseFrame()?;
            }
            (info.LastPresentTime, t_acq)
            }
            }
        };
        let t_copy = qpc();
        sink.clear();
        // Admission (Codex R1d-2d review): when str0m's pacer is more than DESK_BACKLOG_HI ms behind, skip frames
        // before encoding (the reference chain stays intact) until it is under DESK_BACKLOG_LO ms.
        if let Some(r) = &rtc {
            let b = r.backlog_ms.load(std::sync::atomic::Ordering::Relaxed);
            if b > backlog_hi { paused = true; } else if b < backlog_lo { paused = false; }
            if paused { skipped_backlog += 1; backlog_skips_total += 1; }
        }
        // The ladder decides on every captured frame, also while admission holds frames back: that is exactly
        // the congestion it has to react to (Codex R1d-2f review).
        if let (Some(l), Some(r)) = (ladder.as_mut(), &rtc) {
            let target = r.target_bps.load(std::sync::atomic::Ordering::Relaxed);
            if let Some(lv) = l.update(Instant::now(), target, backlog_skips_total) {
                let (res, fps) = l.levels[lv];
                enc.set_level(res, fps)?;
                force_level_idr = true;
                let (lw, lh) = l.sizes[res];
                println!("ladder: level {lv} -> {lw}x{lh} @ {fps} fps (encoder target {:.1} Mbit/s)", target as f64 / 1e6);
            }
        }
        if paused { continue; }
        if let Some(l) = ladder.as_mut() {
            // Frame-rate step: encode only every 1/fps (capture keeps running at the source rate).
            let fps = l.levels[l.cur].1;
            if fps < a.fps && last_encode.is_some_and(|t| t.elapsed().as_secs_f64() < 1.0 / fps as f64 - 0.004) { skipped_fps += 1; continue; }
            let (_, conv_l) = &mut level_tex[l.levels[l.cur].0];
            conv_l.convert(&tex)?;
            // SAFETY: plain flush of the immediate context.
            unsafe { ctx.Flush(); }
        }
        last_encode = Some(Instant::now());
        let hard_idr = rtc.as_ref().is_some_and(|r| r.need_idr.swap(false, std::sync::atomic::Ordering::Relaxed)) || std::mem::take(&mut force_level_idr);
        if hard_idr { if let Some(r) = &rtc { r.want_idr.store(false, std::sync::atomic::Ordering::Relaxed); } last_idr = Some(Instant::now()); }
        let want_idr = rtc.as_ref().is_some_and(|r| {
            r.want_idr.load(std::sync::atomic::Ordering::Relaxed)
                && last_idr.is_none_or(|t| t.elapsed() >= idr_min)
                && r.want_idr.swap(false, std::sync::atomic::Ordering::Relaxed)
        });
        if want_idr { last_idr = Some(Instant::now()); idr_count += 1; }
        if rtc.is_some() && last_idr_log.elapsed() >= std::time::Duration::from_secs(2) {
            println!("idr: {idr_count} forced IDRs in last 2 s | frames skipped for send backlog {skipped_backlog} | for fps step {skipped_fps}");
            skipped_fps = 0;
            idr_count = 0;
            skipped_backlog = 0;
            last_idr_log = Instant::now();
        }
        if let Some(r) = &rtc {
            // Follow the bandwidth estimate (target already damped in webrtc.rs); skip tiny changes.
            let target = r.target_bps.load(std::sync::atomic::Ordering::Relaxed) as u32;
            if target > 0 && (target as f64 - enc.bps as f64).abs() > enc.bps as f64 * 0.05 {
                enc.set_bitrate(target)?;
                println!("encoder bitrate -> {:.1} Mbit/s", target as f64 / 1e6);
            }
        }
        let (n, key) = enc.encode(frames, &mut sink, frames == 0 || want_idr || hard_idr, frames == 0 || hard_idr)?;
        let t_bs = qpc();
        if let Some(r) = &rtc {
            // Approximate the present instant on the Instant clock for RTP timestamps.
            let captured = Instant::now() - std::time::Duration::from_secs_f64(ms(t_bs - present).max(0.0) / 1000.0);
            if input::PAUSED.load(std::sync::atomic::Ordering::Relaxed) && resume_input_at.is_none() {
                resume_input_at = Some(Instant::now() + std::time::Duration::from_millis(400));
            }
            if r.ready.load(std::sync::atomic::Ordering::Relaxed) && !r.send(webrtc::Frame { data: sink.clone(), captured }) {
                r.want_idr.store(true, std::sync::atomic::Ordering::Relaxed); // queue full: a dropped P-frame breaks the chain, so restart with an IDR
            }
        }
        if let Some(f) = file.as_mut() { f.write_all(&sink)?; }
        if let Some(c) = viewer.as_mut() {
            let pc_ms = ms(t_bs - present) as f32;
            // v2 header (20 bytes): + f64 PC wall-clock ms at send, so the viewer can split out the network time.
            let wall = std::time::SystemTime::now().duration_since(std::time::UNIX_EPOCH).map(|d| d.as_secs_f64() * 1000.0).unwrap_or(0.0);
            let mut head = [0u8; 20];
            head[0..4].copy_from_slice(&(sink.len() as u32).to_le_bytes());
            head[4..8].copy_from_slice(&frames.to_le_bytes());
            head[8..12].copy_from_slice(&pc_ms.to_le_bytes());
            head[12..20].copy_from_slice(&wall.to_le_bytes());
            if c.write_all(&head).and_then(|_| c.write_all(&sink)).is_err() { println!("viewer disconnected"); break; }
        }
        cap.push(ms(t_acq - present));
        copy.push(ms(t_copy - t_acq));
        encode.push(ms(t_bs - t_copy));
        total.push(ms(t_bs - present));
        sizes.push(n as f64 / 1024.0);
        bytes += n;
        frames += 1;
        if key { keyframes += 1; }
    }
    let secs = start.elapsed().as_secs_f64();
    println!("{}", cap.line("present->acquire"));
    println!("{}", copy.line("acquire->copied"));
    println!("{}", encode.line("copied->bitstream"));
    println!("{}", total.line("present->bitstream"));
    println!("frames {frames} in {secs:.1}s = {:.1} fps encoded | presents merged into later frames {skipped_presents} | pointer-only updates {pointer_only} | idle timeouts (100 ms) {timeouts}",
        frames as f64 / secs);
    println!("bitstream {:.2} Mbit/s avg | frame size p50 {:.1} KiB p95 {:.1} KiB max {:.1} KiB | keyframes {keyframes}",
        bytes as f64 * 8.0 / secs / 1e6, sizes.pct(0.5), sizes.pct(0.95), sizes.pct(1.0));
    println!("SUMMARY|{}|{:.1}|{:.2}|{:.2}|{:.2}|{:.2}|{:.2}|{:.2}|{:.2}|{:.2}|{:.2}",
        a.label, frames as f64 / secs, cap.pct(0.5), cap.pct(0.95), copy.pct(0.5), copy.pct(0.95),
        encode.pct(0.5), encode.pct(0.95), total.pct(0.5), total.pct(0.95), bytes as f64 * 8.0 / secs / 1e6);
    break 'outer;
    }
    if agent { ipc::end("expired"); }
    Ok(())
}

const CLOCK_W: u32 = 6 * 70 + 20;
const CLOCK_H: u32 = 130;

/// Draws a 6-digit number as white 7-segment digits (60x110 each) on black into a CLOCK_W x CLOCK_H BGRA buffer.
/// R1d-2f quality ladder (like adaptive streaming, but per frame): bitrate follows the estimate first, then the
/// resolution steps down while keeping 60 fps (smooth motion matters most), and the frame rate halves last.
/// Down fast (the estimate stays under a level's floor for 300 ms, or the send backlog keeps skipping frames),
/// up slowly (3 s above the next level's floor x 1.3).
struct Ladder {
    sizes: Vec<(u32, u32)>,
    /// (index into sizes, fps), best first.
    levels: Vec<(usize, u32)>,
    /// Minimum encoder target (bit/s) for each level.
    floor: Vec<u64>,
    cur: usize,
    below_since: Option<Instant>,
    above_since: Option<Instant>,
    last_change: Instant,
    /// (time, cumulative backlog skips) over the last second: the skip rate is the congestion signal.
    skips: std::collections::VecDeque<(Instant, u64)>,
}

impl Ladder {
    fn new(w: u32, h: u32, fps: u32) -> Self {
        let even = |v: f64| ((v as u32) / 8 * 8).max(16);
        let sizes = vec![(w, h), (even(w as f64 * 0.75), even(h as f64 * 0.75)), (even(w as f64 * 0.5), even(h as f64 * 0.5))];
        let scale: f64 = std::env::var("DESK_LADDER_SCALE").ok().and_then(|v| v.parse().ok()).unwrap_or(1.0);
        let m = |x: f64| (x * scale * 1e6) as u64;
        let half = (fps / 2).max(1);
        let lad = Ladder {
            sizes,
            levels: vec![(0, fps), (1, fps), (2, fps), (2, half)],
            floor: vec![m(6.0), m(3.5), m(1.8), 0],
            cur: 0,
            below_since: None,
            above_since: None,
            last_change: Instant::now(),
            skips: Default::default(),
        };
        for (i, (r, f)) in lad.levels.iter().enumerate() {
            println!("ladder level {i}: {}x{} @ {f} fps, from {:.1} Mbit/s", lad.sizes[*r].0, lad.sizes[*r].1, lad.floor[i] as f64 / 1e6);
        }
        lad
    }

    /// Returns the new level when it changes. `skips` is the cumulative count of frames skipped for send backlog.
    fn update(&mut self, now: Instant, target: u64, skips: u64) -> Option<usize> {
        self.skips.push_back((now, skips));
        while self.skips.front().is_some_and(|&(t, _)| now.duration_since(t).as_millis() > 1000) { self.skips.pop_front(); }
        let recent = skips - self.skips.front().map_or(skips, |&(_, s)| s);
        if target == 0 { return None; }
        let fits = (0..self.levels.len()).find(|&i| target >= self.floor[i]).unwrap_or(self.levels.len() - 1);
        let dwell = now.duration_since(self.last_change).as_millis();
        // Congestion the estimate has not caught up with: >= 6 frames (10% at 60 fps) skipped for the send backlog
        // in the last second. Never upgrade while it lasts, even at the lowest level.
        let congested = recent >= 6;
        if congested { self.above_since = None; }
        let mut next = None;
        if congested && dwell > 500 && self.cur + 1 < self.levels.len() {
            next = Some(self.cur + 1);
        } else if fits > self.cur {
            let since = *self.below_since.get_or_insert(now);
            if now.duration_since(since).as_millis() >= 300 { next = Some(fits); }
        } else {
            self.below_since = None;
        }
        if next.is_none() && !congested && recent == 0 && dwell >= 2000 && self.cur > 0 && target as f64 >= self.floor[self.cur - 1] as f64 * 1.3 {
            let since = *self.above_since.get_or_insert(now);
            if now.duration_since(since).as_secs() >= 3 { next = Some(self.cur - 1); }
        } else if next.is_none() {
            self.above_since = None;
        }
        let n = next?;
        self.cur = n;
        self.below_since = None;
        self.above_since = None;
        self.last_change = now;
        Some(n)
    }
}

fn draw_clock(buf: &mut [u32], value: u64) {
    const SEG: [u8; 10] = [0x3f, 0x06, 0x5b, 0x4f, 0x66, 0x6d, 0x7d, 0x07, 0x7f, 0x6f]; // bits: a b c d e f g
    buf.fill(0xff00_0000);
    let digits = format!("{value:06}");
    for (i, ch) in digits.bytes().enumerate() {
        let m = SEG[(ch - b'0') as usize];
        let (ox, oy, dw, dh, t) = (10 + i as u32 * 70, 10u32, 60u32, 110u32, 10u32);
        let mut rect = |x0: u32, y0: u32, w: u32, h: u32| {
            for y in y0..y0 + h { for x in x0..x0 + w { buf[(y * CLOCK_W + x) as usize] = 0xffff_ffff; } }
        };
        let half = dh / 2;
        if m & 0x01 != 0 { rect(ox, oy, dw, t); }                       // a
        if m & 0x02 != 0 { rect(ox + dw - t, oy, t, half); }            // b
        if m & 0x04 != 0 { rect(ox + dw - t, oy + half, t, half); }     // c
        if m & 0x08 != 0 { rect(ox, oy + dh - t, dw, t); }              // d
        if m & 0x10 != 0 { rect(ox, oy + half, t, half); }              // e
        if m & 0x20 != 0 { rect(ox, oy, t, half); }                     // f
        if m & 0x40 != 0 { rect(ox, oy + half - t / 2, dw, t); }        // g
    }
}
