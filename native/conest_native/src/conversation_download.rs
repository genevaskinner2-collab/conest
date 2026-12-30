use conest_core::conversation_download::admit;

/// Category in the low three bits, automatic permission in bit three.
#[unsafe(no_mangle)]
pub extern "C" fn conest_conversation_download_v1(
    prefix: u64,
    bytes: i64,
    preset: u8,
    network: u8,
    flags: u8,
    photo: u32,
    video: u32,
    voice: u32,
    music: u32,
    file: u32,
) -> i32 {
    admit(
        prefix,
        bytes,
        preset,
        network,
        flags,
        [photo, video, voice, music, file],
    )
    .map_or(-1, |result| {
        result.category as i32 | (i32::from(result.allowed) << 3)
    })
}

#[cfg(test)]
mod tests {
    use super::conest_conversation_download_v1 as admit;

    #[test]
    fn stable_tags_and_invalid_inputs() {
        let audio = u64::from_le_bytes(*b"Audio/\0\0");
        assert_eq!(admit(audio, 4, 3, 0, 112, 1, 2, 3, 4, 5), 11);
        assert_eq!(admit(audio, 4, 3, 0, 113, 1, 2, 3, 4, 5), 2);
        assert_eq!(admit(audio, 4, 3, 0, 115, 1, 2, 3, 4, 5), 12);
        assert_eq!(admit(0, 1, 4, 0, 16, 0, 0, 0, 0, 0), -1);
        assert_eq!(admit(0, 1, 0, 4, 16, 0, 0, 0, 0, 0), -1);
        assert_eq!(admit(0, 1, 0, 0, 128, 0, 0, 0, 0, 0), -1);
        assert_eq!(admit(0, 1, 0, 0, 16, 0, 0, 0, 0, u32::MAX), -1);
        assert_eq!(admit(1 << 48, 1, 0, 0, 16, 0, 0, 0, 0, 0), -1);
    }
}
