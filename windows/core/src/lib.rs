//! Typed Up for Windows: the logic that does not depend on Windows — ported from the Mac app and
//! checked by the same cases, so both apps behave alike. Tested on any machine (`cargo test -p
//! typedup-core`).

pub mod cleanup;
pub mod debounce;
pub mod diagnostics;
pub mod export;
pub mod folders;
pub mod graphics;
pub mod language;
pub mod level;
pub mod meetings;
pub mod mp4;
pub mod progress;
pub mod sides;
pub mod sources;
pub mod stopped;
pub mod timeline;
pub mod transcript;
