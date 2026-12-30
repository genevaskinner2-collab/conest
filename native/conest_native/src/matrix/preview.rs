//! A preview never broadens the ordinary explicit download policy. The SDK
//! decrypts before returning the bytes, so validate again before publishing.
use anyhow::{Result, ensure};
use serde_json::Value;

const PHOTO_MAX: usize = 20 * 1024 * 1024;
const VIDEO_MAX: usize = 64 * 1024 * 1024;
const AUDIO_MAX: usize = 32 * 1024 * 1024;

#[derive(Clone, Copy)]
pub(super) enum Preview {
    None,
    Photo,
    Playback(usize),
}

impl Preview {
    pub(super) fn from_request(request: &Value) -> Result<Self> {
        let playback = match (
            request.get("videoPreviewBytes"),
            request.get("audioPreviewBytes"),
        ) {
            (Some(video), None) => Some((video, VIDEO_MAX)),
            (None, Some(audio)) => Some((audio, AUDIO_MAX)),
            (None, None) => None,
            (Some(_), Some(_)) => anyhow::bail!("Ambiguous Matrix preview"),
        };
        if let Some((size, max)) = playback {
            let bytes = size
                .as_u64()
                .and_then(|n| usize::try_from(n).ok())
                .unwrap_or_default();
            ensure!(
                (1..=max).contains(&bytes)
                    && request["photoPreview"] != true
                    && request["width"].is_null()
                    && request["height"].is_null(),
                "Matrix playback unavailable"
            );
            return Ok(Self::Playback(bytes));
        }
        Ok(if request["photoPreview"] == true {
            Self::Photo
        } else {
            Self::None
        })
    }

    pub(super) fn verify(self, actual: usize) -> Result<()> {
        match self {
            Self::Photo => ensure!(
                (1..=PHOTO_MAX).contains(&actual),
                "Matrix photo unavailable"
            ),
            Self::Playback(bytes) => ensure!(actual == bytes, "Matrix playback unavailable"),
            Self::None => (),
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn audio_budget_and_video_are_mutually_exclusive() {
        let audio = Preview::from_request(&json!({"audioPreviewBytes":AUDIO_MAX})).unwrap();
        assert!(audio.verify(AUDIO_MAX).is_ok());
        assert!(audio.verify(AUDIO_MAX + 1).is_err());
        assert!(Preview::from_request(&json!({"audioPreviewBytes":0})).is_err());
        assert!(Preview::from_request(&json!({"audioPreviewBytes":AUDIO_MAX+1})).is_err());
        assert!(
            Preview::from_request(&json!({"audioPreviewBytes":3,"videoPreviewBytes":3})).is_err()
        );
    }

    #[test]
    fn previews_are_bounded_and_video_must_match_the_reviewed_length() {
        for size in [0_u64, VIDEO_MAX as u64 + 1, u64::MAX] {
            assert!(Preview::from_request(&json!({"videoPreviewBytes":size})).is_err());
        }
        let video = Preview::from_request(&json!({"videoPreviewBytes":VIDEO_MAX})).unwrap();
        assert!(video.verify(VIDEO_MAX).is_ok());
        assert!(video.verify(VIDEO_MAX - 1).is_err());
        assert!(video.verify(VIDEO_MAX + 1).is_err());
        for key in ["photoPreview", "width", "height"] {
            let mut input = json!({"videoPreviewBytes":8});
            input[key] = json!(true);
            assert!(Preview::from_request(&input).is_err());
        }
        let photo = Preview::from_request(&json!({"photoPreview":true,"width":640})).unwrap();
        assert!(photo.verify(0).is_err());
        assert!(photo.verify(PHOTO_MAX).is_ok());
        assert!(photo.verify(PHOTO_MAX + 1).is_err());
        assert!(
            Preview::from_request(&json!({}))
                .unwrap()
                .verify(VIDEO_MAX + 1)
                .is_ok()
        );
    }
}
