//! Which graphics device speech recognition runs on (the app's `worker.rs`), out of the ones ggml lists.

/// The device to run on, as its place in the list (what whisper.cpp takes as `gpu_device`: it counts
/// separate cards and graphics built into the processor alike). `built_in`: for each device in ggml's
/// order, whether it is built into the processor. A separate card comes first; without one, the first
/// built-in device, and only when Settings allow it ("Transcribe on the graphics chip"): it shares the
/// computer's memory and draws its screen, and may be slower than the processor. None: the processor.
pub fn pick(built_in: &[bool], allow_built_in: bool) -> Option<usize> {
    let separate = built_in.iter().position(|built_in| !built_in);
    separate.or((allow_built_in && !built_in.is_empty()).then_some(0))
}

#[cfg(test)]
mod tests {
    use super::pick;

    #[test]
    fn a_separate_card_first_built_in_only_when_allowed() {
        assert_eq!(pick(&[], false), None);
        assert_eq!(pick(&[], true), None);
        // A laptop with both: the separate card, wherever it is in the list, allowed or not.
        assert_eq!(pick(&[true, false], false), Some(1));
        assert_eq!(pick(&[true, false], true), Some(1));
        assert_eq!(pick(&[false, true], true), Some(0));
        // Built-in graphics alone: the processor, unless Settings say otherwise.
        assert_eq!(pick(&[true], false), None);
        assert_eq!(pick(&[true], true), Some(0));
        assert_eq!(pick(&[true, true], true), Some(0));
    }
}
