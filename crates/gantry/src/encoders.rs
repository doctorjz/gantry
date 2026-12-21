//! Which FFmpeg encoders this system uses.
//!
//! On macOS: Apple's VideoToolbox and AudioToolbox encoders, as before.
//!
//! Elsewhere there is no system encoder, so the choice is made here. The
//! defaults follow Scrypted's HomeKit plugin (`common/src/ffmpeg-
//! hardware-acceleration.ts` and `plugins/homekit`, Apache-2.0 / MIT):
//! libx264 at `ultrafast` with no B-frames, FFmpeg's own AAC encoder for
//! AAC-LC, and libfdk_aac only where AAC-ELD is unavoidable.
//!
//! A hardware encoder can be chosen with the `GANTRY_H264_ENCODER`
//! environment variable: `libx264` (default), `vaapi` (Intel and AMD
//! through /dev/dri; `GANTRY_VAAPI_DEVICE` overrides the render node),
//! `nvenc` (Nvidia) or `v4l2m2m` (Raspberry Pi and other SoCs).

use std::sync::OnceLock;

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum H264 {
    VideoToolbox,
    X264,
    Vaapi(String),
    Nvenc,
    V4l2m2m,
}

const DEFAULT_VAAPI_DEVICE: &str = "/dev/dri/renderD128";

impl H264 {
    fn from_env() -> H264 {
        if cfg!(target_os = "macos") {
            return H264::VideoToolbox;
        }
        let choice = std::env::var("GANTRY_H264_ENCODER").unwrap_or_default();
        match choice.trim().to_ascii_lowercase().as_str() {
            "vaapi" | "h264_vaapi" => H264::Vaapi(
                std::env::var("GANTRY_VAAPI_DEVICE").unwrap_or_else(|_| DEFAULT_VAAPI_DEVICE.to_owned()),
            ),
            "nvenc" | "h264_nvenc" => H264::Nvenc,
            "v4l2m2m" | "h264_v4l2m2m" | "v4l2" => H264::V4l2m2m,
            "" | "libx264" | "x264" | "software" => H264::X264,
            other => {
                tracing::warn!("GANTRY_H264_ENCODER={other:?} is not known; using libx264");
                H264::X264
            }
        }
    }

    /// The FFmpeg encoder's name.
    pub(crate) fn name(&self) -> &'static str {
        match self {
            H264::VideoToolbox => "h264_videotoolbox",
            H264::X264 => "libx264",
            H264::Vaapi(_) => "h264_vaapi",
            H264::Nvenc => "h264_nvenc",
            H264::V4l2m2m => "h264_v4l2m2m",
        }
    }

    /// Global options that must come before the first input.
    pub(crate) fn global_args(&self) -> Vec<String> {
        match self {
            H264::Vaapi(device) => vec!["-vaapi_device".into(), device.clone()],
            _ => Vec::new(),
        }
    }

    /// Appended to the scaling filter: hardware encoders that take frames
    /// in their own memory need them uploaded there.
    pub(crate) fn filter_suffix(&self) -> &'static str {
        match self {
            H264::Vaapi(_) => ",format=nv12,hwupload",
            H264::V4l2m2m => ",format=yuv420p",
            _ => "",
        }
    }

    /// The encoder, its profile and level, and the settings that make it
    /// fit for live video. `bitrate` is FFmpeg's form, such as `800k`.
    pub(crate) fn codec_args(&self, profile: &str, level: Option<&str>, bitrate: &str, live: bool) -> Vec<String> {
        let mut args: Vec<String> = vec!["-codec:v".into(), self.name().into()];
        let push = |args: &mut Vec<String>, items: &[&str]| args.extend(items.iter().map(|s| s.to_string()));
        match self {
            H264::VideoToolbox => {
                // Fall back to software encoding rather than failing if
                // the hardware encoder is busy; favour latency when live.
                if live {
                    push(&mut args, &["-realtime", "1"]);
                }
                push(&mut args, &["-allow_sw", "1", "-profile:v", profile]);
                if let Some(level) = level {
                    push(&mut args, &["-level:v", level]);
                }
            }
            H264::X264 => {
                // Scrypted's software settings. `ultrafast` keeps a small
                // box's CPU in hand; zerolatency drops lookahead for live.
                push(&mut args, &["-preset", "ultrafast", "-pix_fmt", "yuv420p"]);
                if live {
                    push(&mut args, &["-tune", "zerolatency"]);
                }
                push(&mut args, &["-profile:v", profile]);
                if let Some(level) = level {
                    push(&mut args, &["-level:v", level]);
                }
                // libx264 ignores -maxrate without a buffer size.
                push(&mut args, &["-bufsize", &double(bitrate)]);
            }
            H264::Vaapi(_) => {
                let profile = if profile == "baseline" { "constrained_baseline" } else { profile };
                push(&mut args, &["-profile:v", profile]);
                if let Some(level) = level {
                    // VAAPI names levels without a trailing ".0".
                    push(&mut args, &["-level:v", level.strip_suffix(".0").unwrap_or(level)]);
                }
                push(&mut args, &["-bufsize", &double(bitrate)]);
            }
            H264::Nvenc => {
                push(&mut args, &["-preset", "p1", "-tune", "ll", "-profile:v", profile]);
                push(&mut args, &["-bufsize", &double(bitrate)]);
            }
            H264::V4l2m2m => {
                // Profile and level are left to the driver: many accept
                // few of the names.
            }
        }
        args
    }
}

/// The video encoder this process uses, chosen once.
pub(crate) fn h264() -> &'static H264 {
    static CHOICE: OnceLock<H264> = OnceLock::new();
    CHOICE.get_or_init(H264::from_env)
}

/// AAC-LC: Apple's encoder on macOS, FFmpeg's own elsewhere.
pub(crate) fn aac_lc() -> &'static str {
    if cfg!(target_os = "macos") {
        "aac_at"
    } else {
        "aac"
    }
}

/// AAC-ELD, which only Apple's encoder and libfdk_aac produce. Debian's
/// FFmpeg is built without libfdk_aac; Gantry offers HomeKit only Opus for
/// live view, so this is used only if AAC-ELD is offered again.
pub(crate) fn aac_eld_encoder() -> &'static [&'static str] {
    if cfg!(target_os = "macos") {
        // Profile 38 is AAC-ELD, which this encoder does not accept by name.
        &["-codec:a", "aac_at", "-profile:a", "38", "-aac_at_mode", "cvbr"]
    } else {
        &["-codec:a", "libfdk_aac", "-profile:a", "aac_eld"]
    }
}

/// The decoder for AAC-ELD sent by Apple devices, which FFmpeg's own
/// decoder does not handle.
pub(crate) fn aac_eld_decoder() -> &'static str {
    if cfg!(target_os = "macos") {
        "aac_at"
    } else {
        "libfdk_aac"
    }
}

/// `800k` becomes `1600k`; anything else is returned unchanged.
fn double(bitrate: &str) -> String {
    match bitrate.strip_suffix('k').and_then(|n| n.parse::<u64>().ok()) {
        Some(n) => format!("{}k", n * 2),
        None => bitrate.to_owned(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn software_encoding_follows_scrypteds_settings() {
        let line = H264::X264.codec_args("main", Some("4.0"), "300k", true).join(" ");
        assert_eq!(
            line,
            "-codec:v libx264 -preset ultrafast -pix_fmt yuv420p -tune zerolatency -profile:v main -level:v 4.0 -bufsize 600k"
        );
        assert!(!H264::X264.codec_args("high", None, "800k", false).contains(&"-tune".to_owned()));
    }

    #[test]
    fn vaapi_uploads_frames_and_renames_what_it_must() {
        let vaapi = H264::Vaapi("/dev/dri/renderD129".into());
        assert_eq!(vaapi.global_args(), ["-vaapi_device", "/dev/dri/renderD129"]);
        assert_eq!(vaapi.filter_suffix(), ",format=nv12,hwupload");
        let line = vaapi.codec_args("baseline", Some("4.0"), "300k", true).join(" ");
        assert_eq!(line, "-codec:v h264_vaapi -profile:v constrained_baseline -level:v 4 -bufsize 600k");
    }

    #[test]
    fn videotoolbox_keeps_its_old_arguments() {
        let line = H264::VideoToolbox.codec_args("main", Some("4.0"), "300k", true).join(" ");
        assert_eq!(line, "-codec:v h264_videotoolbox -realtime 1 -allow_sw 1 -profile:v main -level:v 4.0");
    }
}
